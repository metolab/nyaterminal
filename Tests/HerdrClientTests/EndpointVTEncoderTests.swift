import Foundation
@testable import HerdrClient
import HostLink
import Testing

// Golden bytes come from herdr v0.9.5's own BlitEncoder, driven the way herdr's client drives it, by the throwaway
// `nya_blit_golden` test in the spike checkout's `src/spike_ssh.rs`. Inputs are compact JSON: cells as runs of
// [count, symbol, fg, bg, modifier, skip, hyperlink], the cursor as [x, y, visible, shape].

@Suite(.timeLimit(.minutes(2))) struct EndpointVTEncoderTests {
    // MARK: Golden bytes

    @Test func everyGoldenCaseIsByteExact() throws {
        let root = try GoldenJSON.object(GoldenJSON.fixture("cases.json"))
        let cases = try GoldenJSON.array(root["cases"])
        #expect(cases.count >= 10)
        for item in cases {
            let golden = try GoldenJSON.dictionary(item)
            try run(golden, name: try GoldenJSON.string(golden["name"]))
        }
    }

    /// One case's steps through one encoder, as herdr's client does: whole frames diffed against the last, patches
    /// through the fast path or, when it refuses them, applied and diffed.
    private func run(_ golden: [String: Any], name: String) throws {
        var encoder = EndpointVTEncoder()
        var kept: EndpointFrame?
        for (index, item) in try GoldenJSON.array(golden["steps"]).enumerated() {
            let step = try GoldenJSON.dictionary(item)
            let expected = try GoldenJSON.bytes(step["out"])
            let label = "\(name) step \(index)"
            if try GoldenJSON.string(step["kind"]) == "frame" {
                let frame = try GoldenJSON.frame(step["frame"])
                let repaint = step["repaint"] as? Bool ?? false
                expectBytes(encoder.encode(frame, after: repaint ? nil : kept), expected, label)
                kept = frame
                continue
            }
            guard var current = kept else { throw HostLinkError.protocolFailure("\(label): patch before a frame") }
            let rows = try GoldenJSON.array(step["rows"]).map(GoldenJSON.row)
            let cursor = try GoldenJSON.cursor(step["cursor"])
            let output: Data
            if let fast = encoder.encodePatch(rows, cursor: cursor, over: current) {
                output = fast
                #expect(step["fallback"] as? Bool == false, "\(label) took the fast path")
                let applied = current.apply(rows, cursor: cursor)
                #expect(applied)
            } else {
                #expect(step["fallback"] as? Bool == true, "\(label) fell back")
                var next = current
                let applied = next.apply(rows, cursor: cursor)
                #expect(applied)
                output = encoder.encode(next, after: current)
                current = next
            }
            expectBytes(output, expected, label)
            kept = current
        }
    }

    @Test func eachPaneOfATwoPaneSurfaceIsCutAndEncodedAsHerdrWould() throws {
        let root = try GoldenJSON.object(GoldenJSON.fixture("panes.json"))
        let surface = try GoldenJSON.frame(root["surface"])
        let next = try GoldenJSON.frame(root["next"])
        let panes = try GoldenJSON.array(root["panes"])
        #expect(panes.count == 2)
        for item in panes {
            let pane = try GoldenJSON.dictionary(item)
            let name = try GoldenJSON.string(pane["name"])
            let values = try GoldenJSON.array(pane["rect"]).map(GoldenJSON.int)
            let rect = EndpointRect(x: UInt16(values[0]), y: UInt16(values[1]), width: UInt16(values[2]),
                                    height: UInt16(values[3]))
            let steps = try GoldenJSON.array(pane["steps"]).map(GoldenJSON.dictionary)
            let first = surface.cropped(to: rect)
            let second = next.cropped(to: rect)
            #expect(first == (try GoldenJSON.frame(steps[0]["frame"])), "\(name) first cut")
            #expect(second == (try GoldenJSON.frame(steps[1]["frame"])), "\(name) second cut")
            var encoder = EndpointVTEncoder()
            expectBytes(encoder.encode(first, after: nil), try GoldenJSON.bytes(steps[0]["out"]), "\(name) first")
            expectBytes(encoder.encode(second, after: first), try GoldenJSON.bytes(steps[1]["out"]), "\(name) second")
        }
    }

    @Test func widthsMatchUnicodeWidthForEveryScalar() throws {
        let root = try GoldenJSON.object(GoldenJSON.fixture("widths.json"))
        let forms: [(String, (Unicode.Scalar) -> String)] = [
            ("alone", { String($0) }), ("vs16", { "\($0)\u{FE0F}" }), ("vs15", { "\($0)\u{FE0E}" }),
            ("modifier", { "\($0)\u{1F3FD}" }), ("zwj", { "\u{1F600}\u{200D}\($0)" }), ("alef", { "\($0)\u{627}" }),
        ]
        for (name, form) in forms {
            let runs = try GoldenJSON.array(root[name]).map { try GoldenJSON.array($0).map(GoldenJSON.int) }
            var wrong: [UInt32] = []
            for (index, run) in runs.enumerated() {
                let end = index + 1 < runs.count ? runs[index + 1][0] : 0x110000
                for value in run[0]..<end {
                    guard let scalar = Unicode.Scalar(UInt32(value)) else { continue }
                    if EndpointCellWidth.stringWidth(form(scalar)) != run[1] { wrong.append(UInt32(value)) }
                }
            }
            #expect(wrong.isEmpty, "\(name): \(wrong.prefix(10).map { String($0, radix: 16) })")
        }
        for item in try GoldenJSON.array(root["sequences"]) {
            let pair = try GoldenJSON.array(item)
            let text = try GoldenJSON.string(pair[0])
            #expect(EndpointCellWidth.stringWidth(text) == (try GoldenJSON.int(pair[1])), "\(text.debugDescription)")
        }
        #expect(EndpointCellWidth.of("ｶ\u{FF9E}") == 2)
        #expect(EndpointCellWidth.of("") == 0)
        #expect(EndpointCellWidth.of("\u{1B}") == 1)
    }

    // MARK: Cutting a surface

    @Test func aWideSymbolCutByTheRightEdgeIsASpaceInItsStyle() {
        var frame = Self.frame(width: 6, height: 1, symbols: ["a", "b", "中", "", "c", "d"])
        frame.cells[2].background = 0x0200_1020
        let cut = frame.cropped(to: EndpointRect(x: 0, y: 0, width: 3, height: 1))
        #expect(cut.cells.map(\.symbol) == ["a", "b", " "])
        #expect(cut.cells[2].background == 0x0200_1020)
        var encoder = EndpointVTEncoder()
        let bytes = encoder.encode(cut, after: nil)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("中"))
    }

    @Test func theSecondHalfOfAWideSymbolStartedLeftOfTheCutIsASpace() {
        let frame = Self.frame(width: 6, height: 1, symbols: ["a", "b", "中", "", "c", "d"])
        let cut = frame.cropped(to: EndpointRect(x: 3, y: 0, width: 3, height: 1))
        #expect(cut.cells.map(\.symbol) == [" ", "c", "d"])
        let whole = frame.cropped(to: EndpointRect(x: 2, y: 0, width: 3, height: 1))
        #expect(whole.cells.map(\.symbol) == ["中", "", "c"])
    }

    @Test func coverageIsCountedFromTheRowStartAsTheEncoderCountsIt() {
        // "中" at 1 covers 2, so the "文" at 2 is drawn over and starts nothing; 3 is a cell of its own.
        let frame = Self.frame(width: 5, height: 1, symbols: ["x", "中", "文", "y", "z"])
        #expect(frame.cropped(to: EndpointRect(x: 2, y: 0, width: 3, height: 1)).cells.map(\.symbol) == [" ", "y", "z"])
    }

    @Test func aCutKeepsTheCursorInsideMovedAndTheLinks() {
        var frame = Self.frame(width: 4, height: 3, symbols: Array(repeating: "x", count: 12))
        frame.hyperlinks = ["https://example.com"]
        frame.cells[5].hyperlink = 0
        frame.cursor = EndpointCursor(x: 2, y: 1, visible: true, shape: 5)
        frame.graphics = Data([1, 2, 3])
        let cut = frame.cropped(to: EndpointRect(x: 1, y: 1, width: 2, height: 2))
        #expect(cut.width == 2 && cut.height == 2 && cut.cells.count == 4)
        #expect(cut.cursor == EndpointCursor(x: 1, y: 0, visible: true, shape: 5))
        #expect(cut.hyperlinks == frame.hyperlinks && cut.cells[0].hyperlink == 0)
        #expect(cut.graphics.isEmpty)
        #expect(frame.cropped(to: EndpointRect(x: 0, y: 2, width: 2, height: 1)).cursor == nil)
    }

    @Test func aCutPastTheFrameIsBlankThere() {
        let frame = Self.frame(width: 2, height: 1, symbols: ["a", "b"])
        let cut = frame.cropped(to: EndpointRect(x: 1, y: 0, width: 3, height: 2))
        #expect(cut.cells == [frame.cells[1], .blank, .blank, .blank, .blank, .blank])
    }

    // MARK: Applying patches

    @Test func patchRowsAreWrittenInOrderAndTheCursorReplaced() {
        var frame = Self.frame(width: 4, height: 2, symbols: Array(repeating: " ", count: 8))
        frame.cursor = EndpointCursor(x: 0, y: 0, visible: true, shape: 0)
        let rows = [
            EndpointPatchRow(x: 1, y: 1, cells: Self.cells(["a", "b", "c"])),
            EndpointPatchRow(x: 2, y: 1, cells: Self.cells(["Z"])),
            EndpointPatchRow(x: 0, y: 0, cells: Self.cells(["中", ""])),
        ]
        let applied = frame.apply(rows, cursor: nil)
        #expect(applied)
        #expect(frame.cells.map(\.symbol) == ["中", "", " ", " ", " ", "a", "Z", "c"])
        #expect(frame.cursor == nil)
    }

    @Test func aRowPastTheEdgeOrEmptyIsRefusedAndNothingChanges() {
        let original = Self.frame(width: 3, height: 2, symbols: Array(repeating: "x", count: 6))
        let good = EndpointPatchRow(x: 0, y: 0, cells: Self.cells(["a"]))
        let refused = [
            EndpointPatchRow(x: 2, y: 0, cells: Self.cells(["a", "b"])),
            EndpointPatchRow(x: 0, y: 2, cells: Self.cells(["a"])),
            EndpointPatchRow(x: 1, y: 1, cells: []),
        ]
        for row in refused {
            var frame = original
            let applied = frame.apply([good, row], cursor: EndpointCursor(x: 1, y: 1, visible: true, shape: 0))
            #expect(!applied)
            #expect(frame == original)
        }
    }

    @Test func theFastPathRefusesWhatHerdrsRefuses() {
        var frame = Self.frame(width: 4, height: 2, symbols: Array(repeating: "x", count: 8))
        frame.hyperlinks = ["https://example.com"]
        frame.cells[7].hyperlink = 0
        var fresh = EndpointVTEncoder()
        let unpainted = fresh.encodePatch([], cursor: nil, over: frame)
        #expect(unpainted == nil)
        var encoder = EndpointVTEncoder()
        _ = encoder.encode(frame, after: nil)
        let linked = EndpointCell(symbol: "l", foreground: 0, background: 0, modifier: 0, skip: false, hyperlink: 0)
        let refused: [[EndpointPatchRow]] = [
            [EndpointPatchRow(x: 3, y: 1, cells: Self.cells(["a"]))],
            [EndpointPatchRow(x: 0, y: 0, cells: [linked])],
            [EndpointPatchRow(x: 3, y: 0, cells: Self.cells(["a", "b"]))],
            [EndpointPatchRow(x: 0, y: 0, cells: Self.cells(["a", "b"])),
             EndpointPatchRow(x: 1, y: 0, cells: Self.cells(["c"]))],
        ]
        for rows in refused {
            let output = encoder.encodePatch(rows, cursor: nil, over: frame)
            #expect(output == nil, "\(rows)")
        }
        let nothing = encoder.encodePatch([], cursor: frame.cursor, over: frame)
        #expect(nothing == Data())
    }

    @Test func theFirstFrameClearsAndARepaintDoesNot() {
        let frame = Self.frame(width: 2, height: 1, symbols: ["a", "b"])
        var encoder = EndpointVTEncoder()
        let clear = "\u{1B}[2J"
        let first = String(decoding: encoder.encode(frame, after: nil), as: UTF8.self)
        let repaint = String(decoding: encoder.encode(frame, after: nil), as: UTF8.self)
        encoder.reset()
        let afterReset = String(decoding: encoder.encode(frame, after: nil), as: UTF8.self)
        #expect(first.contains(clear) && !repaint.contains(clear) && afterReset.contains(clear))
    }

    // MARK: Cost

    @Test func aFullFrameOfAWideSurfaceIsCheap() {
        let symbols = ["a", "中", "", "é", "👍🏽", "", " ", "─", "x", "y"]
        var frame = Self.frame(width: 160, height: 45, symbols: (0..<7200).map { symbols[$0 % symbols.count] })
        for index in stride(from: 0, to: frame.cells.count, by: 7) {
            frame.cells[index].foreground = UInt32(0x0200_0000 | index)
            frame.cells[index].modifier = 1
        }
        var changed = frame
        for index in stride(from: 0, to: changed.cells.count, by: 13) { changed.cells[index].symbol = "z" }
        var encoder = EndpointVTEncoder()
        let clock = ContinuousClock()
        var size = 0
        let full = clock.measure { for _ in 0..<10 { size = encoder.encode(frame, after: nil).count } }
        let diff = clock.measure { for _ in 0..<10 { _ = encoder.encode(changed, after: frame) } }
        print("160x45: full frame \(full / 10), \(size) bytes; diff of 1 in 13 cells \(diff / 10)")
        #expect(size > 7200)
    }

    // MARK: Helpers

    private static func cells(_ symbols: [String]) -> [EndpointCell] {
        symbols.map { EndpointCell(symbol: $0, foreground: 0, background: 0, modifier: 0, skip: false, hyperlink: nil) }
    }

    private static func frame(width: UInt16, height: UInt16, symbols: [String]) -> EndpointFrame {
        EndpointFrame(cells: cells(symbols), width: width, height: height, cursor: nil, hyperlinks: [], graphics: Data())
    }

    private func expectBytes(_ actual: Data, _ expected: Data, _ label: String,
                             sourceLocation: SourceLocation = #_sourceLocation) {
        guard actual != expected else { return }
        let pairs = Array(zip(actual, expected))
        let first = pairs.firstIndex { $0.0 != $0.1 } ?? pairs.count
        func around(_ data: Data) -> String {
            String(decoding: data.dropFirst(max(first - 40, 0)).prefix(100), as: UTF8.self).debugDescription
        }
        let message = "\(label): \(actual.count) bytes, want \(expected.count); first difference at \(first)\n"
            + "got  \(around(actual))\nwant \(around(expected))"
        Issue.record(Comment(rawValue: message), sourceLocation: sourceLocation)
    }
}

/// Test-only reading of the golden JSON.
private enum GoldenJSON {
    static func fixture(_ name: String) throws -> Data {
        guard let url = Bundle.module.url(forResource: "Fixtures/endpoint-vt/\(name)", withExtension: nil) else {
            throw failure("fixture \(name)")
        }
        return try Data(contentsOf: url)
    }

    static func object(_ data: Data) throws -> [String: Any] {
        try dictionary(try JSONSerialization.jsonObject(with: data))
    }

    static func dictionary(_ value: Any?) throws -> [String: Any] {
        guard let value = value as? [String: Any] else { throw failure("object") }
        return value
    }

    static func array(_ value: Any?) throws -> [Any] {
        guard let value = value as? [Any] else { throw failure("array") }
        return value
    }

    static func string(_ value: Any?) throws -> String {
        guard let value = value as? String else { throw failure("string") }
        return value
    }

    static func int(_ value: Any?) throws -> Int {
        guard let value = value as? NSNumber else { throw failure("number") }
        return value.intValue
    }

    static func bytes(_ value: Any?) throws -> Data {
        guard let data = Data(base64Encoded: try string(value)) else { throw failure("base64") }
        return data
    }

    static func cells(_ value: Any?) throws -> [EndpointCell] {
        try array(value).flatMap { item -> [EndpointCell] in
            let run = try array(item)
            let cell = EndpointCell(
                symbol: try string(run[1]), foreground: UInt32(try int(run[2])), background: UInt32(try int(run[3])),
                modifier: UInt16(try int(run[4])), skip: try int(run[5]) != 0,
                hyperlink: run[6] is NSNull ? nil : UInt32(try int(run[6]))
            )
            return Array(repeating: cell, count: try int(run[0]))
        }
    }

    static func cursor(_ value: Any?) throws -> EndpointCursor? {
        if value is NSNull { return nil }
        let parts = try array(value)
        return EndpointCursor(x: UInt16(try int(parts[0])), y: UInt16(try int(parts[1])),
                              visible: parts[2] as? Bool ?? false, shape: UInt8(try int(parts[3])))
    }

    static func frame(_ value: Any?) throws -> EndpointFrame {
        let frame = try dictionary(value)
        return EndpointFrame(
            cells: try cells(frame["cells"]), width: UInt16(try int(frame["w"])), height: UInt16(try int(frame["h"])),
            cursor: try cursor(frame["cursor"]), hyperlinks: try array(frame["links"]).map(string), graphics: Data()
        )
    }

    static func row(_ value: Any) throws -> EndpointPatchRow {
        let row = try dictionary(value)
        return EndpointPatchRow(x: UInt16(try int(row["x"])), y: UInt16(try int(row["y"])), cells: try cells(row["cells"]))
    }

    private static func failure(_ what: String) -> Error {
        HostLinkError.protocolFailure("golden JSON: expected \(what)")
    }
}

import Foundation
import Testing
@testable import HerdrClient

// The golden files under Fixtures/endpoint/golden were written by herdr v0.9.5's own types and bincode (a test in the
// spike checkout, `nya_golden` in src/spike_ssh.rs), so these compare this codec with herdr, not with itself. The
// ssh-*.bin files are real server frames recorded over SSH by the spike.

private func endpointFixture(_ name: String) throws -> Data {
    guard let url = Bundle.module.url(forResource: "Fixtures/endpoint/\(name)", withExtension: nil) else {
        throw BincodeError.invalid("no fixture \(name)")
    }
    return try Data(contentsOf: url)
}

private func golden(_ name: String, _ ext: String = "bin") throws -> Data {
    try endpointFixture("golden/\(name).\(ext)")
}

/// Splits a stream of `[u32 LE length][payload]` frames.
private func frames(_ stream: Data) throws -> [Data] {
    var frames: [Data] = []
    var index = stream.startIndex
    while index < stream.endIndex {
        let prefix = stream[index..<min(index + 4, stream.endIndex)]
        guard let length = EndpointFraming.payloadLength(prefix: Data(prefix)),
              index + 4 + length <= stream.endIndex else { throw BincodeError.truncated }
        frames.append(Data(stream[(index + 4)..<(index + 4 + length)]))
        index += 4 + length
    }
    return frames
}

private func key(_ code: EndpointKey.Code, _ modifiers: UInt8) -> EndpointInputEvent {
    .key(EndpointKey(code: code, modifiers: modifiers))
}

private func cell(
    _ symbol: String, _ foreground: UInt32, _ background: UInt32, _ modifier: UInt16, _ skip: Bool, _ link: UInt32?
) -> EndpointCell {
    EndpointCell(
        symbol: symbol, foreground: foreground, background: background, modifier: modifier, skip: skip, hyperlink: link
    )
}

private func rect(_ x: UInt16, _ y: UInt16, _ width: UInt16, _ height: UInt16) -> EndpointRect {
    EndpointRect(x: x, y: y, width: width, height: height)
}

// MARK: - What herdr's golden test encoded, as Swift values

private enum Expected {
    static let keyCodes: [EndpointKey.Code] = [
        .backspace, .enter, .left, .right, .up, .down, .home, .end, .pageUp, .pageDown, .tab, .backTab, .delete,
        .insert, .escape, .character("a"), .character("é"), .character("漢"), .character("🙂"), .function(1),
        .function(12), .function(255), .null,
    ]

    static var keyEvents: [EndpointInputEvent] {
        var events = keyCodes.enumerated().map { key($0.element, UInt8($0.offset)) }
        events.append(.key(EndpointKey(
            code: .character("é"), modifiers: 0xFF, kind: .repeated, repeatCount: 300, shiftedCodepoint: 0x1F600,
            generatedText: "É🙂", tracksRelease: true, physicalKeyID: 70_000
        )))
        events.append(.key(EndpointKey(
            code: .enter, modifiers: 2, kind: .release, repeatCount: 0, shiftedCodepoint: 250, generatedText: "",
            tracksRelease: false, physicalKeyID: 251
        )))
        return events
    }

    static let mixedEvents: [EndpointInputEvent] = [
        .text("héllo 🙂"),
        .paste("line1\nline2\t漢"),
        .mouse(EndpointMouse(kind: .down(.left), column: 0, row: 0, modifiers: 0, lines: 1)),
        .mouse(EndpointMouse(kind: .up(.right), column: 251, row: 300, modifiers: 4, lines: 1)),
        .mouse(EndpointMouse(kind: .drag(.middle), column: 65_535, row: 7, modifiers: 8, lines: 1)),
        .mouse(EndpointMouse(kind: .moved, column: 3, row: 4)),
        .mouse(EndpointMouse(kind: .scrollUp, column: 1, row: 2, modifiers: 2, lines: 3)),
        .mouse(EndpointMouse(kind: .scrollDown, column: 1, row: 2, modifiers: 0, lines: 300)),
        .mouse(EndpointMouse(kind: .scrollLeft, column: 1, row: 2)),
        .mouse(EndpointMouse(kind: .scrollRight, column: 1, row: 2)),
    ]

    static let clientMessages: [(String, EndpointClientMessage)] = [
        ("client-control", .control(kind: "endpoint.hello.v1", data: #"{"generation":1}"#)),
        ("client-control-long", .control(
            kind: "endpoint.health.ping.v1", data: "é漢🙂" + String(repeating: "x", count: 300)
        )),
        ("client-resize", .resize(cols: 251, rows: 24, cellWidth: 70_000, cellHeight: 300)),
        ("client-pane-keys", .paneInput(paneID: "w1:p2", events: keyEvents)),
        ("client-pane-mixed", .paneInput(paneID: "工作:p1", events: mixedEvents)),
        ("client-pane-empty", .paneInput(paneID: "", events: [])),
        ("client-request", .request(
            bootID: "1481547-179395476437531138",
            json: #"{"id":"nya-1","method":"pane.focus","params":{"pane_id":"w1:p2"}}"#
        )),
        ("client-theme-fg", .hostTheme(.defaultForeground(red: 0xEE, green: 0xDD, blue: 0xCC))),
        ("client-theme-bg", .hostTheme(.defaultBackground(red: 0x10, green: 0x20, blue: 0xFF))),
        ("client-theme-palette", .hostTheme(.palette([
            EndpointPaletteColor(index: 0, red: 1, green: 2, blue: 3),
            EndpointPaletteColor(index: 255, red: 251, green: 252, blue: 253),
        ]))),
        ("client-theme-dark", .hostTheme(.appearance(dark: true))),
        ("client-theme-light", .hostTheme(.appearance(dark: false))),
        ("client-focus-true", .focus(true)),
        ("client-focus-false", .focus(false)),
        ("client-detach", .detach),
    ]

    static func assetKey(_ source: EndpointGraphicsSource, _ format: EndpointGraphicsFormat) -> EndpointGraphicsAssetKey {
        EndpointGraphicsAssetKey(
            source: source, imageWidth: 70_000, imageHeight: 2, format: format, dataLength: 300,
            dataFingerprint: .max
        )
    }

    static let paneKey = assetKey(.terminal(target: .pane(paneID: "w1:p1"), imageID: 70_000), .png)

    static let firstPane = EndpointPane(
        paneID: "w1:p1", contentRevision: 251, rect: rect(0, 0, 2, 2), innerRect: rect(0, 0, 2, 1),
        scrollbarRect: rect(1, 0, 1, 1),
        scroll: EndpointScrollMetrics(offsetFromBottom: 0, maxOffsetFromBottom: 1 << 33, viewportRows: 300),
        focused: true, mouseReporting: false, sgrPixelMouse: true, alternateScreenActive: false, pixelWidth: 70_000,
        pixelHeight: 250
    )

    static let cells = [
        cell("a", 0, 0, 0, false, nil),
        cell("漢", 0x02FF_8000, 0x0100_00FB, 0xF001, false, 0),
        cell("", 0x02FF_8000, 0x0100_00FB, 0xF001, true, 0),
        cell("👩‍💻", 0x10, 0x0200_0000, 0x0100, false, 70_000),
        cell("e\u{301}", 7, 0, 1, false, nil),
        cell(" ", 0, 0, 0, false, nil),
    ]

    static var surface: EndpointSurfaceFrame {
        let frame = EndpointFrame(
            cells: cells, width: 3, height: 2, cursor: EndpointCursor(x: 2, y: 1, visible: true, shape: 5),
            hyperlinks: ["https://example.com/é"], graphics: Data([0x1B, 0x5F, 0x47, 0xFF, 0])
        )
        let second = EndpointPane(
            paneID: "w1:p2", contentRevision: 0, rect: rect(2, 0, 1, 2), innerRect: rect(2, 0, 1, 2),
            scrollbarRect: nil, scroll: nil, focused: false, mouseReporting: true, sgrPixelMouse: false,
            alternateScreenActive: true, pixelWidth: 0, pixelHeight: 0
        )
        let popup = EndpointPopup(
            terminalID: "popup-1", title: "Popup ✨", width: .cells(300), height: .percent(50),
            frame: EndpointFrame(
                cells: [cell("p", 1, 2, 3, false, nil)], width: 1, height: 1, cursor: nil, hyperlinks: [],
                graphics: Data()
            ),
            mouseReporting: true, sgrPixelMouse: false, pixelWidth: 8, pixelHeight: 16
        )
        let placement = EndpointGraphicsPlacement(
            asset: paneKey, logicalPlacementID: 70_000, x: 1, y: 251, cols: 2, rows: 3, sourceX: 4, sourceY: 5,
            sourceWidth: 600, sourceHeight: 70_001, xOffset: 7, yOffset: 8, z: -1_000_000_000, scrollbackOffset: 9
        )
        let graphics = EndpointGraphicsScene(
            assets: [EndpointGraphicsAsset(key: paneKey, data: Data((0...255).map { UInt8($0) } + (0..<44).map { UInt8($0) }))],
            placements: [placement],
            retainedAssets: [
                assetKey(.paneLayer(paneID: "w1:p2", layerID: "layer"), .rgb),
                assetKey(.terminal(target: .popup(terminalID: "popup-1"), imageID: 1), .rgba),
            ]
        )
        return EndpointSurfaceFrame(
            bootID: "boot-é", projectionRevision: 1 << 40, surfaceRevision: 65_536, frame: frame,
            panes: [firstPane, second],
            splits: [
                EndpointSplit(
                    direction: .vertical, position: 300, area: rect(0, 0, 3, 2), hitRect: rect(1, 0, 1, 2),
                    path: [true, false, true]
                ),
                EndpointSplit(
                    direction: .horizontal, position: 1, area: rect(0, 0, 3, 2), hitRect: rect(0, 1, 3, 1), path: []
                ),
            ],
            popup: popup, graphics: graphics
        )
    }

    static var serverMessages: [(String, EndpointServerMessage)] {
        [
            ("server-shutdown-none", .shutdown(reason: nil)),
            ("server-shutdown-some", .shutdown(reason: "bye é")),
            ("server-clipboard", .clipboard(base64: "aGVsbG8=")),
            ("server-bell", .bell(count: 300)),
            ("server-surface", .surface(surface)),
            ("server-surface-minimal", .surface(EndpointSurfaceFrame(
                bootID: "b", projectionRevision: 0, surfaceRevision: 1,
                frame: EndpointFrame(cells: [], width: 0, height: 0, cursor: nil, hyperlinks: [], graphics: Data()),
                panes: [], splits: [], popup: nil, graphics: EndpointGraphicsScene()
            ))),
            ("server-patch", .patch(EndpointSurfacePatch(
                bootID: "boot-é", projectionRevision: 1 << 40, baseSurfaceRevision: 65_536, surfaceRevision: 65_537,
                rows: [
                    EndpointPatchRow(x: 1, y: 0, cells: Array(cells[1..<3])),
                    EndpointPatchRow(x: 0, y: 1, cells: [cell("Z", 3, 4, 5, false, nil)]),
                ],
                panes: [firstPane], cursor: EndpointCursor(x: 300, y: 1, visible: false, shape: 0)
            ))),
            ("server-patch-nocursor", .patch(EndpointSurfacePatch(
                bootID: "b", projectionRevision: 2, baseSurfaceRevision: 3, surfaceRevision: 4, rows: [], panes: [],
                cursor: nil
            ))),
            ("server-response-chunk", .responseChunk(
                bootID: "boot", requestID: "nya-1", isFinal: true,
                data: Data(#"{"id":"nya-1","result":{"type":"ok"}}"#.utf8)
            )),
            ("server-response-chunk-partial", .responseChunk(
                bootID: "boot", requestID: "nya-2", isFinal: false, data: Data([0xE6, 0xBC])
            )),
            ("server-control", .control(kind: "endpoint.welcome.v1", data: #"{"generation":1}"#)),
            ("server-shell-error", .shellError("nope 🙅")),
            ("server-title-some", .windowTitle("vim — é")),
            ("server-title-none", .windowTitle(nil)),
            ("server-welcome", .ignored(tag: 0)),
            ("server-reload-sound", .ignored(tag: 7)),
            ("server-mouse-capture", .ignored(tag: 8)),
            ("server-keyboard-report-all", .ignored(tag: 17)),
            ("server-notify", .ignored(tag: 4)),
        ]
    }
}

@Suite("Endpoint codec against herdr's bincode")
struct EndpointCodecTests {
    @Test func clientMessagesEncodeAsHerdrDoes() throws {
        for (name, message) in Expected.clientMessages {
            let expected = try golden(name)
            #expect(message.payload() == expected, "\(name)")
            #expect(EndpointFraming.framed(message.payload()).dropFirst(4) == expected, "\(name)")
        }
    }

    @Test func serverMessagesDecodeAsHerdrEncodedThem() throws {
        for (name, expected) in Expected.serverMessages {
            #expect(try EndpointServerMessage.decode(golden(name)) == expected, "\(name)")
        }
    }

    @Test func symbolsKeepTheirScalars() throws {
        // Swift compares strings by canonical equivalence; a decoder that normalized would still compare equal.
        guard case let .surface(surface) = try EndpointServerMessage.decode(golden("server-surface")) else {
            Issue.record("not a surface")
            return
        }
        #expect(surface.frame.cells.map { Array($0.symbol.unicodeScalars) } == Expected.cells.map {
            Array($0.symbol.unicodeScalars)
        })
        #expect(surface.frame.cells[4].symbol.unicodeScalars.count == 2)
    }

    @Test func aDecomposedCharacterGoesPrecomposed() {
        let decomposed = EndpointClientMessage.paneInput(paneID: "p", events: [key(.character("e\u{301}"), 0)])
        let precomposed = EndpointClientMessage.paneInput(paneID: "p", events: [key(.character("\u{E9}"), 0)])
        #expect(decomposed.payload() == precomposed.payload())
    }

    @Test func framingIsALittleEndianLength() {
        let payload = Data(repeating: 7, count: 0x0102_03)
        let framed = EndpointFraming.framed(payload)
        #expect(Array(framed.prefix(4)) == [0x03, 0x02, 0x01, 0x00])
        #expect(framed.dropFirst(4) == payload)
        #expect(EndpointFraming.maxFrameBytes == 2 * 1024 * 1024)
        #expect(EndpointFraming.payloadLength(prefix: Data([1, 2, 3])) == nil)
    }
}

@Suite("Endpoint codec on bad input")
struct EndpointCodecRobustnessTests {
    private static let decodedGoldens = [
        "server-shutdown-some", "server-clipboard", "server-bell", "server-surface", "server-surface-minimal",
        "server-patch", "server-patch-nocursor", "server-response-chunk", "server-control", "server-shell-error",
        "server-title-some",
    ]

    @Test func everyTruncationThrows() throws {
        for name in Self.decodedGoldens {
            let payload = try golden(name)
            for length in 0..<payload.count {
                #expect(throws: BincodeError.self, "\(name) cut to \(length)") {
                    try EndpointServerMessage.decode(payload.prefix(length))
                }
            }
        }
    }

    @Test func trailingBytesThrow() throws {
        for name in Self.decodedGoldens {
            #expect(throws: BincodeError.self, "\(name)") {
                try EndpointServerMessage.decode(golden(name) + [0])
            }
        }
    }

    @Test func unknownTagsThrow() {
        for tag: UInt8 in [21, 100, 250] {
            #expect(throws: BincodeError.self) { try EndpointServerMessage.decode(Data([tag])) }
        }
        #expect(throws: BincodeError.self) { try EndpointServerMessage.decode(Data([251, 21, 0])) }
        #expect(throws: BincodeError.truncated) { try EndpointServerMessage.decode(Data()) }
    }

    @Test func corruptedBytesNeverCrash() throws {
        // A fixed pseudo-random walk, so a failure reproduces.
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(truncatingIfNeeded: state >> 33)
        }
        for name in Self.decodedGoldens {
            let payload = try golden(name)
            for _ in 0..<300 {
                var corrupted = payload
                for _ in 0..<(1 + next() % 3) {
                    let index = next() % corrupted.count
                    corrupted[index] = UInt8(truncatingIfNeeded: next())
                }
                _ = try? EndpointServerMessage.decode(corrupted)
            }
        }
    }

    @Test func forgedLengthsThrowWithoutAllocating() {
        let lengths: [[UInt8]] = [
            [253, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF],  // u64::MAX
            [253, 0, 0, 0, 0, 0, 0, 0, 0x80],  // above Int.max
            [252, 0xFF, 0xFF, 0xFF, 0xFF],
            [10],  // one more than what follows
        ]
        for length in lengths {
            // Clipboard: one string.
            #expect(throws: BincodeError.truncated) {
                try EndpointServerMessage.decode(Data([5] + length + Array(repeating: 0x61, count: 9)))
            }
            // A surface's boot id, then the cell count of its frame.
            #expect(throws: BincodeError.truncated) {
                try EndpointServerMessage.decode(Data([13, 1, 0x62, 0, 0] + length + [0]))
            }
            // A response chunk's bytes.
            #expect(throws: BincodeError.truncated) {
                try EndpointServerMessage.decode(Data([18, 0, 0, 1] + length + [1, 2, 3]))
            }
        }
    }

    @Test func badTagsAndBytesThrow() {
        let cases: [(String, [UInt8])] = [
            ("bool 2", [18, 0, 0, 2, 0]),
            ("option 2", [3, 2]),
            ("varint marker 254", [9, 254, 0, 0]),
            ("varint marker 255", [9, 255]),
            ("u32 marker for a u16", [9, 252, 1, 0, 0, 0]),
            ("u64 marker for a u32 tag", [253, 5, 0, 0, 0, 0, 0, 0, 0]),
            ("invalid UTF-8", [5, 2, 0xC3, 0x28]),
            ("lone continuation byte", [15, 1, 0x80]),
            ("surrogate", [15, 3, 0xED, 0xA0, 0x80]),
            ("split direction 2", [13, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2]),
        ]
        for (name, bytes) in cases {
            #expect(throws: BincodeError.self, "\(name)") { try EndpointServerMessage.decode(Data(bytes)) }
        }
    }

    @Test func varintsAcceptWideEncodingsAsBincodeDoes() throws {
        #expect(try EndpointServerMessage.decode(Data([9, 251, 5, 0])) == .bell(count: 5))
        #expect(try EndpointServerMessage.decode(Data([251, 9, 0, 251, 0x2C, 0x01])) == .bell(count: 300))
    }

    @Test func writerVarintBoundaries() throws {
        let cases: [(UInt64, [UInt8])] = [
            (0, [0]), (250, [250]), (251, [251, 251, 0]), (65_535, [251, 0xFF, 0xFF]),
            (65_536, [252, 0, 0, 1, 0]), (0xFFFF_FFFF, [252, 0xFF, 0xFF, 0xFF, 0xFF]),
            (1 << 32, [253, 0, 0, 0, 0, 1, 0, 0, 0]),
        ]
        for (value, bytes) in cases {
            var writer = BincodeWriter()
            writer.u64(value)
            #expect(Array(writer.data) == bytes, "\(value)")
            var reader = BincodeReader(writer.data)
            #expect(try reader.u64() == value)
        }
        for value: Int32 in [0, -1, 1, 125, -126, .max, .min, -1_000_000_000] {
            var writer = BincodeWriter()
            writer.i32(value)
            var reader = BincodeReader(writer.data)
            #expect(try reader.i32() == value)
        }
        var writer = BincodeWriter()
        writer.i32(-1)
        writer.i32(1)
        #expect(Array(writer.data) == [1, 2])
    }
}

@Suite("Endpoint frames recorded from a real server")
struct EndpointRecordedFrameTests {
    @Test(arguments: ["ssh-seq", "ssh-top", "ssh-less"])
    func everyFrameDecodes(name: String) throws {
        let payloads = try frames(endpointFixture("\(name).bin"))
        #expect(!payloads.isEmpty)
        // `top` was recorded after its surface, so its patches can only be checked loosely.
        var size: (width: Int, height: Int)?
        var surfaces = 0
        var patches = 0
        for payload in payloads {
            #expect(payload.count <= EndpointFraming.maxFrameBytes)
            let message = try EndpointServerMessage.decode(payload)
            switch message {
            case let .surface(surface):
                surfaces += 1
                let frame = surface.frame
                #expect(frame.cells.count == Int(frame.width) * Int(frame.height))
                #expect(!surface.panes.isEmpty)
                for pane in surface.panes {
                    #expect(Int(pane.rect.x) + Int(pane.rect.width) <= Int(frame.width))
                    #expect(Int(pane.rect.y) + Int(pane.rect.height) <= Int(frame.height))
                }
                if let cursor = frame.cursor { #expect(cursor.x < frame.width && cursor.y < frame.height) }
                size = (Int(frame.width), Int(frame.height))
            case let .patch(patch):
                patches += 1
                #expect(patch.surfaceRevision > patch.baseSurfaceRevision)
                if let size {
                    for row in patch.rows {
                        #expect(Int(row.y) < size.height)
                        #expect(Int(row.x) + row.cells.count <= size.width)
                    }
                } else {
                    for row in patch.rows { #expect(row.y < 1000 && Int(row.x) + row.cells.count <= 1000) }
                }
            case let .control(kind, data):
                #expect(kind.hasPrefix("endpoint.") || kind.hasPrefix("shell."))
                #expect(!data.isEmpty)
            default:
                Issue.record("unexpected \(message) in \(name)")
            }
        }
        #expect(surfaces + patches > 0)
    }

    @Test func recordedSnapshotsDecode() throws {
        let payloads = try frames(endpointFixture("ssh-less.bin"))
        var snapshots = 0
        for payload in payloads {
            guard case let .control(kind, data) = try EndpointServerMessage.decode(payload),
                  kind == EndpointKinds.snapshot else { continue }
            let snapshot = try JSONDecoder().decode(EndpointShellSnapshot.self, from: Data(data.utf8))
            #expect(!snapshot.bootID.isEmpty)
            #expect(snapshot.focusedTabID != nil)
            snapshots += 1
        }
        #expect(snapshots > 0)
    }
}

@Suite("Endpoint handshake and response JSON")
struct EndpointJSONTests {
    @Test func helloMatchesHerdrsJSON() throws {
        let hello = EndpointHello(cellWidthPx: 8, cellHeightPx: 17, surfaceSize: EndpointHelloSize(cols: 120, rows: 40))
        let ours = try JSONSerialization.jsonObject(with: JSONEncoder().encode(hello)) as? NSDictionary
        let herdrs = try JSONSerialization.jsonObject(with: golden("hello", "json")) as? NSDictionary
        #expect(ours != nil && ours == herdrs)
        guard case let .control(kind, data) = try hello.message() else {
            Issue.record("hello is not a control message")
            return
        }
        #expect(kind == "endpoint.hello.v1")
        #expect(try JSONDecoder().decode(EndpointHello.self, from: Data(data.utf8)) == hello)
    }

    @Test func welcomeDecodes() throws {
        let welcome = try JSONDecoder().decode(EndpointWelcome.self, from: golden("welcome", "json"))
        #expect(welcome.generation == EndpointHello.generation)
        #expect(welcome.serverVersion == "0.9.5")
        #expect(welcome.surfaceCodec == EndpointCodecs.surface)
        #expect(welcome.methods == ["pane.focus", "tab.focus"])
        #expect(welcome.capabilities.contains(EndpointKinds.healthCapability))
        #expect(welcome.capabilities.contains(EndpointCapabilities.agentCompletions))
        #expect(welcome.error == nil)

        let refused = try JSONDecoder().decode(EndpointWelcome.self, from: golden("welcome-error", "json"))
        #expect(refused.error == EndpointWelcome.Failure(code: "unsupported_generation", message: "generation 2 required"))

        let sparse = #"{"generation":1,"server_version":"0.8.2","snapshot_codec":"a","surface_codec":"b","#
            + #""input_codec":"c","blob_codec":"d","future":{"x":1}}"#
        let old = try JSONDecoder().decode(EndpointWelcome.self, from: Data(sparse.utf8))
        #expect(old.methods.isEmpty && old.capabilities.isEmpty && old.error == nil)
    }

    @Test func snapshotDecodes() throws {
        let snapshot = try JSONDecoder().decode(EndpointShellSnapshot.self, from: golden("snapshot", "json"))
        #expect(snapshot.bootID == "boot")
        #expect(snapshot.revision == 7)
        #expect(snapshot.focusedWorkspaceID == "w1")
        #expect(snapshot.focusedTabID == "w1:t2")
        #expect(snapshot.focusedPaneID == "w1:p3")
        #expect(snapshot.workspaces.first?.activeTabID == "w1:t2")
        #expect(snapshot.workspaces.first?.agentStatus == .working)
        #expect(snapshot.tabs.first?.agentStatus == .done)
        #expect(snapshot.panes.first?.cwd == "/home/lyn")
        #expect(snapshot.agents.first?.displayAgent == "Claude")
        #expect(snapshot.agents.first?.stateChangeSequence == 4)

        let minimal = #"{"boot_id":"b","revision":1,"agents":[{"pane_id":"p","workspace_id":"w","tab_id":"t","#
            + #""agent_status":"pondering","state_change_seq":0,"focused":false}]}"#
        let future = try JSONDecoder().decode(EndpointShellSnapshot.self, from: Data(minimal.utf8))
        #expect(future.agents.first?.agentStatus == .unknown)
        #expect(future.workspaces.isEmpty && future.focusedTabID == nil)
    }

    @Test func agentCompletionsDecode() throws {
        let completions = try JSONDecoder().decode(EndpointAgentCompletions.self, from: golden("agent-completions", "json"))
        #expect(completions == EndpointAgentCompletions(bootID: "boot", revision: 9, completions: ["w1:p2": 3]))
    }

    @Test func responsesDecode() throws {
        let success = try EndpointResponse(json: golden("response-success", "json"))
        #expect(success.id == "nya-1")
        #expect(success.errorCode == nil)
        let result = try JSONSerialization.jsonObject(with: #require(success.result)) as? NSDictionary
        #expect(result?["type"] as? String == "pong")
        #expect(result?["protocol"] as? Int == 22)
        #expect(try EndpointResponse.result(of: golden("response-success", "json")) == success.result)

        let failure = try EndpointResponse(json: golden("response-error", "json"))
        #expect(failure.id == "nya-2")
        #expect(failure.result == nil)
        #expect(failure.errorCode == "pane_not_found")
        #expect(failure.errorMessage == "no pane w9:p9")
        #expect(throws: HerdrError.server(code: "pane_not_found", message: "no pane w9:p9")) {
            try EndpointResponse.result(of: golden("response-error", "json"))
        }
        #expect(throws: HerdrError.self) { try EndpointResponse(json: Data("[1]".utf8)) }
        #expect(throws: HerdrError.self) { try EndpointResponse(json: Data(#"{"id":"x"}"#.utf8)) }
    }
}

import CoreText
import Foundation
import NyaCore
@testable import NyaFilesUI
import NyaTerminalUI
import SwiftUI
import XCTest

#if canImport(AppKit)
import AppKit
#endif

private func makeSingleLineJSONData(targetBytes: Int, includeCJK: Bool = false) -> Data {
    var parts: [String] = []
    parts.reserveCapacity(targetBytes / 100 + 2)
    parts.append("{\"meta\":{\"version\":2,\"ok\":true,\"emptyObj\":{},\"emptyArr\":[]},\"items\":[")
    var byteCount = parts[0].utf8.count
    var i = 0
    while byteCount < targetBytes - 40 {
        let entry: String
        if includeCJK {
            entry = (i > 0 ? "," : "")
                + "{\"id\":\(i),\"title\":\"第\(i)项_测试数据_🚀\",\"path\":\"a/b/c\",\"escaped\":\"say \\\"hi\\\" {not:split}\",\"active\":\(i % 2 == 0 ? "true" : "false"),\"score\":\(i).75}"
        } else {
            entry = (i > 0 ? "," : "")
                + "{\"id\":\(i),\"name\":\"item_\(i)_hello_world\",\"active\":\(i % 2 == 0 ? "true" : "false"),\"score\":\(i).25,\"tags\":[\"alpha\",\"beta\",\"gamma\"]}"
        }
        parts.append(entry)
        byteCount += entry.utf8.count
        i += 1
    }
    parts.append("]}")
    return Data(parts.joined().utf8)
}

// MARK: - 1. Streaming JSONPrettyFormatter & SyntaxHighlighter Guard Tests

final class LargeSingleLinePreviewUnitTests: XCTestCase {
    func testJSONPrettyFormatterFormatsLargeSingleLineAndTruncatedPrefixesFast() throws {
        let rawData = makeSingleLineJSONData(targetBytes: 512 * 1024, includeCJK: true)
        let raw = try XCTUnwrap(String(data: rawData, encoding: .utf8))

        let t0 = CFAbsoluteTimeGetCurrent()
        let result = try XCTUnwrap(JSONPrettyFormatter.formatIfBeneficial(raw, fileExtension: "json"))
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000

        XCTAssertTrue(result.isMinified)
        XCTAssertGreaterThan(result.lineCount, 10_000)
        XCTAssertLessThan(elapsedMs, 500, "Formatting 512 KB minified JSON should stay well under 500 ms (took \(elapsedMs) ms)")

        // Must remain valid JSON with identical semantic content and compact empty containers
        XCTAssertTrue(result.formattedText.contains("\"emptyObj\": {}"))
        XCTAssertTrue(result.formattedText.contains("\"emptyArr\": []"))
        XCTAssertTrue(result.formattedText.contains("\"escaped\": \"say \\\"hi\\\" {not:split}\""))
        XCTAssertNotNil(try JSONSerialization.jsonObject(with: Data(result.formattedText.utf8)))

        // Truncated prefix (cut mid-string / mid-object, NOT valid JSON) must STILL format cleanly!
        let truncatedRaw = String(raw.prefix(200_000))
        let truncResult = try XCTUnwrap(JSONPrettyFormatter.formatIfBeneficial(truncatedRaw, fileExtension: "json"))
        XCTAssertTrue(truncResult.isMinified)
        XCTAssertGreaterThan(truncResult.lineCount, 3_000)
    }

    func testJSONPrettyFormatterSkipsCommentsAlreadyFormattedNonJSONAndGiantStringOnly() {
        // 1. JSONC with `//` or `/* */` comments (e.g. tsconfig.json) must NOT be mangled!
        let tsconfig = """
        {
          // compiler options
          "compilerOptions": {"target": "es2022", "strict": true}
        }
        """
        XCTAssertNil(JSONPrettyFormatter.formatIfBeneficial(tsconfig, fileExtension: "json"))

        let blockCommentJSON = "{/* block */\"a\":1,\"b\":2,\"c\":3,\"d\":4}"
        XCTAssertNil(JSONPrettyFormatter.formatIfBeneficial(blockCommentJSON, fileExtension: "json"))

        // 2. Already pretty-printed JSON -> returns nil (no redundant toggle)
        let pretty = """
        {
          "name": "nyaterminal",
          "version": "1.0.0",
          "private": true,
          "scripts": {
            "build": "vite build",
            "test": "vitest"
          }
        }
        """
        XCTAssertNil(JSONPrettyFormatter.formatIfBeneficial(pretty, fileExtension: "json"))

        // 3. Pretty JSON with one giant base64 string value -> formatting adds 0 lines, returns nil
        let giantBase64 = "{\n  \"mime\": \"image/png\",\n  \"data\": \"" + String(repeating: "A", count: 100_000) + "\"\n}"
        XCTAssertNil(JSONPrettyFormatter.formatIfBeneficial(giantBase64, fileExtension: "json"))

        // 4. Non-`.json` extensions (`.jsonl`, `.jsonc`, `.js`, `.txt`) -> returns nil
        let singleLine = "{\"a\":1,\"b\":2,\"c\":3,\"d\":4,\"e\":5}"
        XCTAssertNil(JSONPrettyFormatter.formatIfBeneficial(singleLine, fileExtension: "jsonl"))
        XCTAssertNil(JSONPrettyFormatter.formatIfBeneficial(singleLine, fileExtension: "jsonc"))
        XCTAssertNil(JSONPrettyFormatter.formatIfBeneficial(singleLine, fileExtension: "js"))
        XCTAssertNil(JSONPrettyFormatter.formatIfBeneficial(singleLine, fileExtension: "txt"))

        // 5. UTF-8 BOM + deep nesting caps indent safely
        let deep = "\u{FEFF}" + String(repeating: "[", count: 80) + "1,2,3" + String(repeating: "]", count: 80)
        let deepRes = JSONPrettyFormatter.formatIfBeneficial(deep, fileExtension: "json")
        XCTAssertNotNil(deepRes)
        XCTAssertGreaterThan(deepRes?.lineCount ?? 0, 100)

        // 6. JSON5 single quotes, `#` comments, and arbitrary non-JSON text must abort (`nil`)
        XCTAssertNil(JSONPrettyFormatter.formatIfBeneficial("{'msg': 'hello world', 'a': 1, 'b': 2, 'c': 3}", fileExtension: "json"))
        XCTAssertNil(JSONPrettyFormatter.formatIfBeneficial("{\n# hash comment\n\"a\":1,\"b\":2,\"c\":3}", fileExtension: "json"))
        XCTAssertNil(JSONPrettyFormatter.formatIfBeneficial("{not json at all, with commas, and: colons}", fileExtension: "json"))

        // 7. Escaped backslash before closing quote (`\\"`) + CRLF + truncated trailing escape
        let escapedSlash = "{\"a\":\"foo\\\\\",\"b\":1,\"c\":2,\"d\":3}\r\n"
        let escapedRes = JSONPrettyFormatter.formatIfBeneficial(escapedSlash, fileExtension: "json")
        XCTAssertNotNil(escapedRes)
        XCTAssertTrue(escapedRes?.formattedText.contains("\"a\": \"foo\\\\\"") == true)
        XCTAssertNotNil(JSONPrettyFormatter.formatIfBeneficial("{\"a\":1,\"b\":2,\"c\":3,\"tail\":\"hello\\", fileExtension: "json"))

        // 8. Output amplification bomb (> 24 MiB output ceiling) must abort cleanly without OOM
        let bomb = String(repeating: "[", count: 32)
            + String(repeating: "1,", count: 400_000)
            + "1"
            + String(repeating: "]", count: 32)
        XCTAssertLessThan(bomb.utf8.count, JSONPrettyFormatter.maxFormattableBytes)
        XCTAssertNil(JSONPrettyFormatter.formatIfBeneficial(bomb, fileExtension: "json"))
    }

    func testDecodeTruncatedUTF8HandlesAllMultiByteTailsAndShortInvalidChunks() {
        // 2-byte UTF-8 (`é` = C3 A9), cut after 1 byte
        let twoByte = Data("hello é".utf8)
        XCTAssertEqual(PreviewSession.decodeTruncatedUTF8(twoByte.dropLast(1)), "hello ")

        // 3-byte UTF-8 (`中` = E4 B8 AD), cut after 1 or 2 bytes
        let threeByte = Data("测试中".utf8)
        XCTAssertEqual(PreviewSession.decodeTruncatedUTF8(threeByte.dropLast(1)), "测试")
        XCTAssertEqual(PreviewSession.decodeTruncatedUTF8(threeByte.dropLast(2)), "测试")

        // 4-byte UTF-8 (`🚀` = F0 9F 9A 80), cut after 1, 2, or 3 bytes
        let fourByte = Data("go🚀".utf8)
        XCTAssertEqual(PreviewSession.decodeTruncatedUTF8(fourByte.dropLast(1)), "go")
        XCTAssertEqual(PreviewSession.decodeTruncatedUTF8(fourByte.dropLast(2)), "go")
        XCTAssertEqual(PreviewSession.decodeTruncatedUTF8(fourByte.dropLast(3)), "go")

        // 1..3 byte invalid non-UTF-8 chunks must NOT return empty string `""`
        XCTAssertNil(PreviewSession.decodeTruncatedUTF8(Data([0xFF])))
        XCTAssertNil(PreviewSession.decodeTruncatedUTF8(Data([0xE9, 0x20])))
        XCTAssertNil(PreviewSession.decodeTruncatedUTF8(Data([0x41, 0xA9]))) // Latin-1 © (0xA9 < 0xC0)
    }

    func testSyntaxHighlighterClearsMultilineStateAcrossSkippedUltraLongLine() {
        let code = "/* open comment\n"
            + String(repeating: "x", count: 12_000) + " */\n"
            + "public func ok() -> Int { return 42 }\n"
        let attr = SyntaxHighlighter.highlightDocument(code, fileExtension: "swift", isDark: true)
        let ns = code as NSString
        let afterRange = ns.range(of: "public func ok() -> Int { return 42 }")
        var distinctColors = Set<String>()
        attr.enumerateAttribute(.foregroundColor, in: afterRange, options: []) { val, _, _ in
            if let c = val as? PlatformColor {
                distinctColors.insert(c.description)
            }
        }
        XCTAssertGreaterThanOrEqual(
            distinctColors.count,
            3,
            "Skipping an >8 KB line that closes a multiline comment must not poison subsequent code lines"
        )
    }

    func testSyntaxHighlighterSkipsUltraLongLinesAndNeverBypassesTotalCap() throws {
        // 1. 1.5 MB single-line JSON (exceeds BOTH maxLineTokenizeUTF16 and maxTokenizeUTF16)
        let hugeRaw = try XCTUnwrap(String(data: makeSingleLineJSONData(targetBytes: 1_500_000), encoding: .utf8))

        let t0 = CFAbsoluteTimeGetCurrent()
        let highlighted = SyntaxHighlighter.highlightDocument(
            hugeRaw,
            fileExtension: "json",
            isDark: true,
            fontSize: 14,
            fontName: "JetBrains Mono"
        )
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        XCTAssertLessThan(elapsedMs, 250, "Highlighting a 1.5 MB single-line JSON must skip tokenization instantly (took \(elapsedMs) ms)")

        // Must emit exactly 1 uniform foregroundColor run (NOT 100k+ runs!)
        var runCount = 0
        highlighted.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: highlighted.length), options: []) { _, _, _ in
            runCount += 1
        }
        XCTAssertEqual(runCount, 1, "Ultra-long single line must not generate thousands of color runs")

        // 2. Mixed file: normal lines before & after a 30 KB ultra-long line must STILL be highlighted!
        let mixed = "let alpha = 123\n"
            + "let blob = \"" + String(repeating: "x", count: 30_000) + "\"\n"
            + "func finish() -> Bool { return true }\n"
        let mixedAttr = SyntaxHighlighter.highlightDocument(mixed, fileExtension: "swift", isDark: true)

        var firstLineRuns = 0
        mixedAttr.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: 15), options: []) { _, _, _ in
            firstLineRuns += 1
        }
        XCTAssertGreaterThanOrEqual(firstLineRuns, 3, "Normal line before long line must still be highlighted")

        let nsMixed = mixed as NSString
        let lastLineRange = nsMixed.range(of: "func finish() -> Bool { return true }")
        var lastLineRuns = 0
        mixedAttr.enumerateAttribute(.foregroundColor, in: lastLineRange, options: []) { _, _, _ in
            lastLineRuns += 1
        }
        XCTAssertGreaterThanOrEqual(lastLineRuns, 4, "Normal line after long line must still be highlighted")
    }

    func testPreviewFontDisablesContextualAlternatesAndAvoidsQuadraticShaping() {
        #if canImport(AppKit)
        MainActor.assumeIsolated {
            BundledFonts.register()
        }
        let font = SyntaxHighlighter.resolvePreviewFont(size: 14, name: "JetBrains Mono")
        let settings = font.fontDescriptor.object(forKey: .featureSettings) as? [[AnyHashable: Any]] ?? []
        let hasCaltOff = settings.contains {
            ($0[NSFontDescriptor.FeatureKey.typeIdentifier] as? Int) == kContextualAlternatesType
                && ($0[NSFontDescriptor.FeatureKey.selectorIdentifier] as? Int) == kContextualAlternatesOffSelector
        }
        XCTAssertTrue(hasCaltOff, "Contextual alternates (calt) must be disabled for JetBrains Mono code preview font")

        // Behavioral regression proof: even if a 200 KB single line has 20,000 color attribute runs,
        // the resolved preview font must lay out linearly (<500 ms) instead of CoreText's O(N²) calt hang (>4.5 s).
        let text = String(data: makeSingleLineJSONData(targetBytes: 200_000), encoding: .utf8)!
        let attr = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
        let colors: [NSColor] = [.systemBlue, .systemGreen, .systemOrange, .systemPurple]
        let len = (text as NSString).length
        var pos = 0
        var idx = 0
        attr.beginEditing()
        while pos + 8 < len {
            attr.addAttribute(.foregroundColor, value: colors[idx % colors.count], range: NSRange(location: pos, length: 6))
            pos += 10
            idx += 1
        }
        attr.endEditing()

        let ts = NSTextStorage()
        let lm = NSLayoutManager()
        ts.addLayoutManager(lm)
        let tc = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        lm.addTextContainer(tc)
        ts.setAttributedString(attr)

        let t0 = CFAbsoluteTimeGetCurrent()
        lm.ensureLayout(for: tc)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        XCTAssertLessThan(elapsedMs, 500, "200 KB single-line multi-run CoreText layout must stay linear with calt disabled (took \(elapsedMs) ms)")
        #endif
    }
}

// MARK: - 2. End-to-End macOS PreviewSession + UnifiedPreviewView + MacCodeEditorView Regression Tests

#if canImport(AppKit)
@MainActor
final class LargeSingleLineMacPreviewTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        BundledFonts.register()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("nt-large-json-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        super.tearDown()
    }

    /// Regression test for the macOS hang when opening a large single-line JSON with JetBrains Mono:
    /// verifies truncated UTF-8 decoding (no mojibake), auto-formatting, raw toggle with auto-wrap
    /// protection, full-file loading, and smooth real `NSPanel` + `cacheDisplay` rendering!
    func testLargeSingleLineJSONPreviewWithJetBrainsMonoDoesNotHangAndRendersCleanly() async throws {
        // 1.2 MB single-line JSON containing CJK + emoji so the 512 KB chunk boundary exercises UTF-8 slicing.
        let hugeData = makeSingleLineJSONData(targetBytes: 1_200_000, includeCJK: true)

        let backend = MockFileBackend()
        backend.putFile(nodeId: "host-a", path: "/data/huge.json", data: hugeData, modifiedUnix: 200)
        backend.putFile(nodeId: "host-a", path: "/data/normal.swift", data: Data("let x = 1\n".utf8), modifiedUnix: 200)

        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache")))
        let prefs = AppPreferences()
        XCTAssertEqual(prefs.fontFamily, "JetBrains Mono")

        let session = PreviewSession(
            backend: backend,
            materializer: mat,
            transferService: FileTransferService(backend: backend, materializer: mat),
            clipboardService: FileClipboardService(materializer: mat),
            preferences: prefs
        )
        let jsonItem = PreviewItem(nodeId: "host-a", path: "/data/huge.json", size: UInt64(hugeData.count), modifiedUnix: 200)
        let swiftItem = PreviewItem(nodeId: "host-a", path: "/data/normal.swift", size: 10, modifiedUnix: 200)

        let panel = NSPanel(
            contentRect: NSRect(x: 80, y: 80, width: 900, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.appearance = NSAppearance(named: .darkAqua)
        let hosting = NSHostingView(
            rootView: UnifiedPreviewView(session: session, onClose: {}, onTogglePin: {})
                .preferredColorScheme(.dark)
        )
        panel.contentView = hosting
        panel.orderFrontRegardless()
        defer {
            session.cancelAll()
            panel.close()
        }

        // 1. Open huge single-line JSON — must finish layout + paint well under 2.5 s (previously hung 30-60s+!)
        let openStart = CFAbsoluteTimeGetCurrent()
        session.open(items: [jsonItem, swiftItem], selected: jsonItem)
        try await waitUntil(timeoutSec: 3.0) {
            if case .text = session.contentState { return true }
            return false
        }

        // Verify truncated UTF-8 decoded cleanly without Latin-1 mojibake and defaulted to Formatted view
        guard case .text(let initialContent) = session.contentState else {
            return XCTFail("Expected .text state")
        }
        XCTAssertTrue(initialContent.isTruncated)
        XCTAssertTrue(initialContent.text.contains("测试数据"), "Truncated 512 KB UTF-8 chunk must preserve CJK without Latin-1 mojibake")
        XCTAssertTrue(initialContent.canFormatJSON)
        XCTAssertTrue(initialContent.defaultToFormatted)
        XCTAssertTrue(session.formatJSON)

        // Allow SwiftUI + background syntax highlighting + full bitmap render to settle
        try? await Task.sleep(nanoseconds: 250_000_000)
        panel.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(findEditor(hosting))
        let repFormatted = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: repFormatted)

        let openTotalMs = (CFAbsoluteTimeGetCurrent() - openStart) * 1000
        XCTAssertLessThan(openTotalMs, 2_500, "Opening + formatting + highlighting + painting 512 KB JSON took \(openTotalMs) ms")
        XCTAssertLessThan(editor.textView.frame.width, 5_000, "Formatted JSON must not create a multi-million-pixel-wide textView")
        XCTAssertGreaterThan(distinctColors(in: repFormatted, hostBounds: hosting.bounds, xRange: 80..<480, yRange: 90..<320), 6)

        // 2. Toggle to RAW 512 KB single-line mode — must remain responsive via auto-wrap + no-calt + long-line guard!
        let rawStart = CFAbsoluteTimeGetCurrent()
        session.formatJSON = false
        try? await Task.sleep(nanoseconds: 120_000_000)
        panel.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        let repRaw = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: repRaw)
        let rawTotalMs = (CFAbsoluteTimeGetCurrent() - rawStart) * 1000

        XCTAssertLessThan(rawTotalMs, 1_500, "Toggling to RAW 512 KB single-line JSON took \(rawTotalMs) ms")
        XCTAssertTrue(editor.isEffectiveWordWrapActive, "Ultra-long single line in RAW mode must automatically activate soft word-wrap protection")
        XCTAssertLessThanOrEqual(editor.textView.frame.width, 1_000, "Auto-wrapped RAW single line must match viewport width instead of 4.3M px")
        XCTAssertGreaterThan(distinctColors(in: repRaw, hostBounds: hosting.bounds, xRange: 80..<480, yRange: 90..<320), 3)

        // 3. Toggle back to Formatted & Load Full File (1.2 MB) — must stay fast and keep formatting active!
        session.formatJSON = true
        let fullStart = CFAbsoluteTimeGetCurrent()
        session.loadFullTextFile()
        try await waitUntil(timeoutSec: 4.0) {
            if case .text(let t) = session.contentState { return !t.isTruncated }
            return false
        }
        try? await Task.sleep(nanoseconds: 250_000_000)
        panel.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        let repFull = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: repFull)
        let fullTotalMs = (CFAbsoluteTimeGetCurrent() - fullStart) * 1000

        XCTAssertLessThan(fullTotalMs, 3_000, "Loading & rendering full 1.2 MB single-line JSON took \(fullTotalMs) ms")
        XCTAssertTrue(session.formatJSON)
        XCTAssertLessThan(editor.textView.frame.width, 5_000)

        // 4. Switching to a normal non-JSON file resets formatJSON cleanly
        session.goNext()
        try await waitUntil(timeoutSec: 2.0) {
            if case .text(let t) = session.contentState { return t.fileExtension == "swift" }
            return false
        }
        XCTAssertFalse(session.formatJSON)
    }

    /// Verifies non-JSON single-line minified files (e.g. 512 KB `bundle.min.js`) also never hang
    /// and automatically engage ultra-long line soft-wrap protection.
    func testLargeSingleLineNonJSONFileOpensSmoothlyWithoutHang() async throws {
        let jsChunk = "function a(x,y){return x!==y&&x>=0?x+y:0;}"
        let hugeJS = String(repeating: jsChunk, count: 520_000 / jsChunk.utf8.count)

        let backend = MockFileBackend()
        backend.putFile(nodeId: "host-a", path: "/dist/bundle.min.js", data: Data(hugeJS.utf8), modifiedUnix: 300)
        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache-js")))
        let session = PreviewSession(
            backend: backend,
            materializer: mat,
            transferService: FileTransferService(backend: backend, materializer: mat),
            clipboardService: FileClipboardService(materializer: mat),
            preferences: AppPreferences()
        )
        let item = PreviewItem(nodeId: "host-a", path: "/dist/bundle.min.js", size: UInt64(hugeJS.utf8.count), modifiedUnix: 300)

        let panel = NSPanel(
            contentRect: NSRect(x: 80, y: 80, width: 860, height: 600),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        let hosting = NSHostingView(
            rootView: UnifiedPreviewView(session: session, onClose: {}, onTogglePin: {})
                .preferredColorScheme(.dark)
        )
        panel.contentView = hosting
        panel.orderFrontRegardless()
        defer {
            session.cancelAll()
            panel.close()
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        session.open(items: [item], selected: item)
        try await waitUntil(timeoutSec: 3.0) {
            if case .text = session.contentState { return true }
            return false
        }
        try? await Task.sleep(nanoseconds: 150_000_000)
        panel.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(findEditor(hosting))
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000

        XCTAssertLessThan(elapsedMs, 1_500, "512 KB minified JS must open & draw smoothly (took \(elapsedMs) ms)")
        XCTAssertTrue(editor.isEffectiveWordWrapActive)
        XCTAssertLessThanOrEqual(editor.textView.frame.width, 1_000)
    }

    /// Verifies non-contiguous layout preserves accurate widest-line horizontal scroll width
    /// (including CJK lines) on large multi-line files instead of shrinking to viewport or blowing up to 1e7 px.
    func testLargeMultiLineFilePreservesAccurateHorizontalWidthAcrossScroll() async throws {
        var lines: [String] = []
        lines.reserveCapacity(6_000)
        for i in 0..<6_000 {
            if i == 3_000 {
                // Wide CJK line (~120 CJK chars ≈ 1,680 px > 820 px viewport, still below auto-wrap threshold)
                lines.append("const cjkLine = \"" + String(repeating: "中文测试", count: 30) + "\";")
            } else {
                lines.append("let value_\(i) = \"short_line_\(i)\"; // normal code line")
            }
        }
        let doc = lines.joined(separator: "\n")
        XCTAssertGreaterThan(doc.utf8.count, 200_000)

        let editor = MacCodeEditorView()
        editor.frame = NSRect(x: 0, y: 0, width: 820, height: 560)
        let panel = NSPanel(
            contentRect: NSRect(x: 80, y: 80, width: 820, height: 560),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.contentView = editor
        panel.orderFrontRegardless()
        defer { panel.close() }

        editor.apply(
            text: doc,
            fileExtension: "ts",
            highlightLine: nil,
            fontSize: 14,
            wordWrap: false,
            fontFamily: "JetBrains Mono",
            isDark: true
        )
        panel.layoutIfNeeded()
        panel.displayIfNeeded()

        XCTAssertFalse(editor.isEffectiveWordWrapActive)
        let initialWidth = editor.textView.frame.width
        XCTAssertGreaterThan(initialWidth, 1_400, "Unwrapped large file must accommodate wide CJK line (~1,800 px), got \(initialWidth)")
        XCTAssertLessThan(initialWidth, 5_000, "Unwrapped large file must NOT inflate width to TextKit's 10,000,000 px placeholder")

        // Scroll to the middle — width must remain preserved!
        let midY = editor.textView.frame.height / 2
        editor.scrollView.contentView.scroll(to: NSPoint(x: 0, y: midY))
        editor.scrollView.reflectScrolledClipView(editor.scrollView.contentView)
        panel.displayIfNeeded()
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(editor.textView.frame.width, initialWidth, accuracy: 2.0, "Scrolling with non-contiguous layout must not clobber horizontal frame width")
    }

    /// Verifies terminal `file:line` jump on a 512 KB single-line JSON keeps Raw mode, stays at the
    /// start of line 1 (`y == 0`) instead of jumping to the middle of wrapped fragments, and draws fast.
    func testTerminalLineJumpOnHugeSingleLineJSONKeepsRawStaysAtTopAndDrawsFast() async throws {
        let data = makeSingleLineJSONData(targetBytes: 512_000)
        let backend = MockFileBackend()
        backend.putFile(nodeId: "host-a", path: "/app/payload.json", data: data, modifiedUnix: 10)
        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache-jump")))
        let session = PreviewSession(
            backend: backend,
            materializer: mat,
            transferService: FileTransferService(backend: backend, materializer: mat),
            clipboardService: FileClipboardService(materializer: mat),
            preferences: AppPreferences()
        )
        let item = PreviewItem(nodeId: "host-a", path: "/app/payload.json", size: UInt64(data.count), modifiedUnix: 10)

        let panel = NSPanel(
            contentRect: NSRect(x: 80, y: 80, width: 860, height: 600),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        let hosting = NSHostingView(
            rootView: UnifiedPreviewView(session: session, onClose: {}, onTogglePin: {})
                .preferredColorScheme(.dark)
        )
        panel.contentView = hosting
        panel.orderFrontRegardless()
        defer {
            session.cancelAll()
            panel.close()
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        session.open(items: [item], selected: item, highlightLine: 1)
        try await waitUntil(timeoutSec: 3.0) {
            if case .text = session.contentState { return true }
            return false
        }
        try? await Task.sleep(nanoseconds: 150_000_000)
        panel.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(findEditor(hosting))
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000

        XCTAssertFalse(session.formatJSON, "Opening a specific line highlight must stay in Raw mode so line numbers match")
        XCTAssertLessThan(elapsedMs, 1_500, "512 KB single-line JSON with highlightLine: 1 took \(elapsedMs) ms")
        XCTAssertLessThanOrEqual(editor.scrollView.documentVisibleRect.minY, 5.0, "Highlighting line 1 of an ultra-long wrapped line must scroll to the start of line 1, not the middle")
    }

    /// Verifies `loadFullTextFile()` preserves user's explicit Raw toggle instead of snapping back to Formatted.
    func testLoadFullTextFilePreservesUserExplicitRawToggle() async throws {
        let hugeData = makeSingleLineJSONData(targetBytes: 700_000)
        let backend = MockFileBackend()
        backend.putFile(nodeId: "host-a", path: "/data/rawpref.json", data: hugeData, modifiedUnix: 10)
        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache-rawpref")))
        let session = PreviewSession(
            backend: backend,
            materializer: mat,
            transferService: FileTransferService(backend: backend, materializer: mat),
            clipboardService: FileClipboardService(materializer: mat),
            preferences: AppPreferences()
        )
        let item = PreviewItem(nodeId: "host-a", path: "/data/rawpref.json", size: UInt64(hugeData.count), modifiedUnix: 10)
        session.open(items: [item], selected: item)
        try await waitUntil(timeoutSec: 3.0) {
            if case .text(let t) = session.contentState { return t.isTruncated && t.canFormatJSON }
            return false
        }
        XCTAssertTrue(session.formatJSON)

        // User explicitly switches to Raw before loading the full file
        session.formatJSON = false
        session.loadFullTextFile()
        try await waitUntil(timeoutSec: 4.0) {
            if case .text(let t) = session.contentState { return !t.isTruncated }
            return false
        }
        XCTAssertFalse(session.formatJSON, "loadFullTextFile() must respect the user's explicit Raw mode choice")
    }

    /// Verifies horizontal scrolling past short lines preserves macOS gutter line numbers AND that
    /// narrow 3-byte UTF-8 symbols (`─`, `0xE2`) do not outrank wider ASCII lines during width estimation.
    func testHorizontalScrollPreservesGutterNumbersAndNarrow3ByteSymbolsDontClipWidth() async throws {
        var lines: [String] = []
        lines.reserveCapacity(7_000)
        for i in 0..<7_000 {
            if i == 3_200 {
                // 90 narrow box-drawing chars (`0xE2 0x94 0x80`) — 1 cell wide each
                lines.append(String(repeating: "─", count: 90))
            } else if i == 3_500 {
                // 145 ASCII chars — genuinely wider (~1,220 px) than 90 `─` chars (~756 px)
                lines.append("const wideAscii = \"" + String(repeating: "a", count: 125) + "\";")
            } else {
                lines.append("x = \(i)")
            }
        }
        let doc = lines.joined(separator: "\n")
        XCTAssertGreaterThan(doc.utf8.count, 50_000)

        let editor = MacCodeEditorView()
        editor.frame = NSRect(x: 0, y: 0, width: 760, height: 500)
        let panel = NSPanel(
            contentRect: NSRect(x: 80, y: 80, width: 760, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.contentView = editor
        panel.orderFrontRegardless()
        defer { panel.close() }

        editor.apply(
            text: doc,
            fileExtension: "ts",
            highlightLine: nil,
            fontSize: 14,
            wordWrap: false,
            fontFamily: "JetBrains Mono",
            isDark: true
        )
        panel.layoutIfNeeded()
        panel.displayIfNeeded()

        XCTAssertGreaterThan(
            editor.textView.frame.width,
            1_150,
            "145-char ASCII line must not be clipped by 90 narrow 3-byte `─` symbols (got \(editor.textView.frame.width))"
        )

        // Scroll horizontally far past the short top lines (`x = 0`, `x = 1`, ...) and verify gutter still draws digits!
        editor.scrollView.contentView.scroll(to: NSPoint(x: 420, y: 0))
        editor.scrollView.reflectScrolledClipView(editor.scrollView.contentView)
        panel.displayIfNeeded()
        let gutterBounds = editor.gutter.bounds
        let gutterRep = try XCTUnwrap(editor.gutter.bitmapImageRepForCachingDisplay(in: gutterBounds))
        editor.gutter.cacheDisplay(in: gutterBounds, to: gutterRep)
        let gutterColors = distinctColors(
            in: gutterRep,
            hostBounds: gutterBounds,
            xRange: 4..<max(5, Int(gutterBounds.width) - 4),
            yRange: 8..<180
        )
        XCTAssertGreaterThan(gutterColors, 3, "Gutter line numbers must remain visible when scrolled horizontally past short lines")
    }

    /// Verifies deep `scrollToLine` on a large wrapped file expands height cleanly (not clamped above target)
    /// and switching to a second file resets scroll offset to `y == 0` before layout.
    func testDeepScrollToLineOnLargeWrappedFileAndScrollResetOnFileSwitch() async throws {
        let lines = (1...3_000).map { "line_\($0): " + String(repeating: "abc ", count: 25) }
        let docA = lines.joined(separator: "\n")
        let docB = (1...3_000).map { "second_file_line_\($0): hello world" }.joined(separator: "\n")

        let editor = MacCodeEditorView()
        editor.frame = NSRect(x: 0, y: 0, width: 720, height: 480)
        let panel = NSPanel(
            contentRect: NSRect(x: 80, y: 80, width: 720, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.contentView = editor
        panel.orderFrontRegardless()
        defer { panel.close() }

        editor.apply(
            text: docA,
            fileExtension: "txt",
            highlightLine: 2_500,
            fontSize: 14,
            wordWrap: true,
            fontFamily: "JetBrains Mono",
            isDark: true
        )
        try? await Task.sleep(nanoseconds: 120_000_000)
        panel.layoutIfNeeded()
        panel.displayIfNeeded()

        let scrolledY = editor.scrollView.documentVisibleRect.minY
        XCTAssertGreaterThan(scrolledY, 20_000, "Deep scrollToLine(2500) on a large wrapped file must scroll down to line 2500 (got y=\(scrolledY))")

        // Switching to a second file without highlightLine must reset scroll cleanly to top (y == 0)
        editor.apply(
            text: docB,
            fileExtension: "txt",
            highlightLine: nil,
            fontSize: 14,
            wordWrap: true,
            fontFamily: "JetBrains Mono",
            isDark: true
        )
        panel.layoutIfNeeded()
        panel.displayIfNeeded()
        XCTAssertLessThanOrEqual(editor.scrollView.documentVisibleRect.minY, 1.0, "Switching files must reset scroll position to y=0")
    }

    // MARK: - Helpers

    private func findEditor(_ view: NSView) -> MacCodeEditorView? {
        if let match = view as? MacCodeEditorView { return match }
        for sub in view.subviews {
            if let found = findEditor(sub) { return found }
        }
        return nil
    }

    private func distinctColors(
        in rep: NSBitmapImageRep,
        hostBounds: NSRect,
        xRange: Range<Int>,
        yRange: Range<Int>
    ) -> Int {
        let scale = max(1, rep.pixelsWide / max(1, Int(hostBounds.width)))
        var colors = Set<UInt32>()
        for y in stride(from: yRange.lowerBound * scale, to: min(rep.pixelsHigh, yRange.upperBound * scale), by: 2) {
            for x in stride(from: xRange.lowerBound * scale, to: min(rep.pixelsWide, xRange.upperBound * scale), by: 2) {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                    let key = (UInt32(c.redComponent * 255) << 16)
                        | (UInt32(c.greenComponent * 255) << 8)
                        | UInt32(c.blueComponent * 255)
                    colors.insert(key)
                }
            }
        }
        return colors.count
    }

    private func waitUntil(timeoutSec: Double = 3.0, condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(condition(), "Timed out waiting for large preview condition")
    }
}
#endif

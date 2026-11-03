import Testing
@testable import FeatureFiles

/// The preview's colouring: what each kind of text comes out as, and that nothing is lost on the way.
@Suite(.timeLimit(.minutes(1))) struct SyntaxHighlighterTests {
    private func kinds(_ line: String, in file: String) -> [(String, SyntaxHighlighter.Kind?)] {
        let lines = SyntaxHighlighter(fileName: file).highlight(line)
        return (lines.first ?? []).map { ($0.text, $0.kind) }
    }

    private func kind(of word: String, in line: String, file: String) -> SyntaxHighlighter.Kind? {
        kinds(line, in: file).first { $0.0 == word }?.1
    }

    @Test func everyCharacterIsKeptInOrder() {
        let text = "let x = \"a // b\" // note\n/* one\n two */ var y = 0x2A\n\nend"
        let lines = SyntaxHighlighter(fileName: "a.swift").highlight(text)
        #expect(lines.map { $0.map(\.text).joined() }.joined(separator: "\n") == text)
        #expect(lines.count == 5)
    }

    @Test func swiftKindsAreTold() {
        let line = "let name: String = \"nya\" // greeting"
        #expect(kind(of: "let", in: line, file: "a.swift") == .keyword)
        #expect(kind(of: "String", in: line, file: "a.swift") == .type)
        #expect(kind(of: "\"nya\"", in: line, file: "a.swift") == .string)
        #expect(kind(of: "// greeting", in: line, file: "a.swift") == .comment)
        #expect(kind(of: "42", in: "x = 42", file: "a.swift") == .number)
    }

    @Test func aBlockCommentRunsOverLines() {
        let lines = SyntaxHighlighter(fileName: "a.c").highlight("int a; /* start\nstill\nend */ int b;")
        #expect(lines[1] == [SyntaxHighlighter.Segment(text: "still", kind: .comment)])
        #expect(lines[2].first == SyntaxHighlighter.Segment(text: "end */", kind: .comment))
        #expect(lines[2].contains(SyntaxHighlighter.Segment(text: "int", kind: .keyword)))
    }

    @Test func aLongStringRunsOverLines() {
        let lines = SyntaxHighlighter(fileName: "a.py").highlight("s = \"\"\"one\ntwo\n\"\"\"\nx = 1")
        #expect(lines[1] == [SyntaxHighlighter.Segment(text: "two", kind: .string)])
        #expect(lines[3].contains(SyntaxHighlighter.Segment(text: "1", kind: .number)))
    }

    @Test func aHashIsACommentOnlyWhereItStartsOne() {
        #expect(kind(of: "# note", in: "echo hi # note", file: "run.sh") == .comment)
        #expect(kinds("echo $#", in: "run.sh").allSatisfy { $0.1 != .comment })
    }

    @Test func anApostropheInAWordIsNotAString() {
        #expect(kinds("// don't", in: "a.rs").count == 1)
        #expect(kinds("let it = 'a'; don't", in: "a.js").filter { $0.1 == .string }.map(\.0) == ["'a'"])
    }

    @Test func markupTagsAndMarkdownHeadings() {
        #expect(kind(of: "plist", in: "<plist version=\"1.0\">", file: "Info.plist") == .tag)
        #expect(kind(of: "\"1.0\"", in: "<plist version=\"1.0\">", file: "Info.plist") == .attribute)
        #expect(kind(of: "# Title", in: "# Title", file: "README.md") == .keyword)
        #expect(kind(of: "`code`", in: "some `code` here", file: "README.md") == .string)
    }

    @Test func anUnknownFileIsPlainAndScriptsAreKnownByName() {
        #expect(!SyntaxHighlighter(fileName: "notes.txt").colours)
        #expect(kinds("if x then", in: "notes.txt").map(\.1) == [nil])
        #expect(SyntaxHighlighter(fileName: "Makefile").colours)
        #expect(SyntaxHighlighter(fileName: "Dockerfile").colours)
    }

    @Test func aLuaBlockCommentIsNotTakenForALineComment() {
        let lines = SyntaxHighlighter(fileName: "a.lua").highlight("--[[ one\ntwo ]] local x")
        #expect(lines[1].first == SyntaxHighlighter.Segment(text: "two ]]", kind: .comment))
        #expect(lines[1].contains(SyntaxHighlighter.Segment(text: "local", kind: .keyword)))
    }
}

import Foundation
@testable import FeatureTerminal
import Testing

/// libghostty's own paste, from whatever path, never leaves as keys.
@Suite(.timeLimit(.minutes(1))) struct TerminalPasteFenceTests {
    private let opening = Data("\u{1b}[200~".utf8)
    private let closing = Data("\u{1b}[201~".utf8)

    @Test func keysPassUntouched() {
        var fence = TerminalPasteFence()
        #expect(fence.take(Data("x".utf8)) == .keys(Data("x".utf8)))
        #expect(fence.take(Data("\u{1b}[A".utf8)) == .keys(Data("\u{1b}[A".utf8)))
        #expect(fence.take(Data("\r".utf8)) == .keys(Data("\r".utf8)))
    }

    /// As libghostty writes it: opening, text, closing.
    @Test func threeWritesAreOnePaste() {
        var fence = TerminalPasteFence()
        #expect(fence.take(opening) == nil)
        #expect(fence.take(Data("rm one\nrm two".utf8)) == nil)
        #expect(fence.take(closing) == .paste("rm one\nrm two"))
        #expect(fence.take(Data("y".utf8)) == .keys(Data("y".utf8)))
    }

    @Test func oneWriteIsOnePaste() {
        var fence = TerminalPasteFence()
        #expect(fence.take(opening + Data("a\nb".utf8) + closing) == .paste("a\nb"))
    }

    /// Whatever comes before a write that ends the paste is the paste, so none of it is typed.
    @Test func nothingBetweenTheBracketsIsTyped() {
        var fence = TerminalPasteFence()
        #expect(fence.take(opening + Data("a".utf8) + closing + Data("\rrm -rf ~\r".utf8)) == nil)
        #expect(fence.take(closing) == .paste("a\u{1b}[201~\rrm -rf ~\r"))
    }

    @Test func aPasteThatNeverClosesIsDroppedAtItsBound() {
        var fence = TerminalPasteFence(limit: 8)
        #expect(fence.take(opening) == nil)
        #expect(fence.take(Data("12345".utf8)) == nil)
        #expect(fence.take(Data(String(repeating: "6", count: 20).utf8)) == nil)
        #expect(fence.take(Data("z".utf8)) == .keys(Data("z".utf8)), "keys again after the bound")
    }
}

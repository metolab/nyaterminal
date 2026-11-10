import CoreGraphics
@testable import DesignSystem
import Testing

/// A terminal keeps its size while someone writes: a keyboard or the input box taking room pushes it up rather than resizing it.
/// See "The input box" in docs/ARCHITECTURE.md.
@MainActor
struct SteadyHeightTests {
    private let rest = CGRect(x: 0, y: 0, width: 390, height: 600)

    @Test func heldItKeepsItsHeightAtTheBottom() {
        var steady = SteadyHeight()
        #expect(steady.frame(in: rest, holding: false) == rest)
        let pushed = CGRect(x: 0, y: 0, width: 390, height: 280)
        let frame = steady.frame(in: pushed, holding: true)
        #expect(frame.size == rest.size)
        #expect(frame.maxY == pushed.maxY, "its last rows stay in sight, just above what took the room")
        // The input box growing line by line under it pushes it further, still at the same size.
        #expect(steady.frame(in: CGRect(x: 0, y: 0, width: 390, height: 200), holding: true).size == rest.size)
    }

    @Test func letGoItTakesItsRoom() {
        var steady = SteadyHeight()
        _ = steady.frame(in: rest, holding: false)
        let draft = CGRect(x: 0, y: 0, width: 390, height: 560)
        // A box left with a few lines in it when the keyboard went: the terminal is smaller from then on, and that is kept next.
        #expect(steady.frame(in: draft, holding: false) == draft)
        let frame = steady.frame(in: CGRect(x: 0, y: 0, width: 390, height: 300), holding: true)
        #expect(frame.height == 560)
    }

    @Test func aTurnedScreenOrMoreRoomIsFilled() {
        var steady = SteadyHeight()
        _ = steady.frame(in: rest, holding: false)
        let turned = CGRect(x: 0, y: 0, width: 844, height: 200)
        #expect(steady.frame(in: turned, holding: true) == turned)
        let taller = CGRect(x: 0, y: 0, width: 390, height: 700)
        #expect(steady.frame(in: taller, holding: true) == taller, "the box gone, a send's room comes back at once")
    }

    @Test func nothingKeptNothingHeld() {
        var steady = SteadyHeight()
        let small = CGRect(x: 0, y: 0, width: 390, height: 280)
        #expect(steady.frame(in: small, holding: true) == small)
    }

    @Test func theHoldIsOnWhileAWriterHasTheKeys() {
        var wanted = true
        let hold = HeightHold { wanted }
        #expect(!hold.isOn)
        hold.began("box")
        #expect(hold.isOn)
        hold.began("surface")
        hold.ended("box")
        #expect(hold.isOn, "the keys went from the box to the terminal, and the keyboard stayed")
        wanted = false
        #expect(!hold.isOn, "a hardware keyboard holds nothing")
        wanted = true
        hold.ended("surface")
        #expect(!hold.isOn)
    }
}

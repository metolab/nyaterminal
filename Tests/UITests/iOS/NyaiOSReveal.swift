import XCTest

/// Reaching a control in a list: scrolled to until it can be tapped, clear of the keyboard and the bars.
extension NyaiOSUITests {
    /// Scrolls the list that holds the control until it can be tapped: the files panel's for a file, else the frontmost form.
    func reveal(_ id: String) -> XCUIElement {
        let target = element(id)
        let files = element("files.list")
        // The list that holds it, not one behind a sheet. By index: "the list containing it" is gone once a scroll drops the row.
        let holder = app.collectionViews.allElementsBoundByIndex.last { $0.descendants(matching: .any)[id].exists }
        let list = id.hasPrefix("files.") && files.exists ? files : holder ?? app.collectionViews.firstMatch
        // Which way it was last seen to be. Never seen: down the list, and only that way, as a swipe the other way on a sheet at
        // its top pulls the sheet away.
        var up = true, seen = false
        for _ in 0..<14 {
            switch place(of: target, id: id) {
            case .clear: return target
            case .underBar: up = false
            // Under the bar it is not hittable either, so by where it is. Gone from the list: on the way it was going.
            case .belowOrHidden: if target.exists { up = isLow(target, in: list) }
            }
            seen = seen || target.exists
            scroll(list, up: up, fine: seen)
        }
        return target
    }

    private enum Place { case clear, underBar, belowOrHidden }

    /// By the list's middle, not the keyboard's top: an iPad's form sheet ends above the keyboard, and a row below the sheet is
    /// above the keyboard.
    private func isLow(_ target: XCUIElement, in list: XCUIElement) -> Bool {
        target.frame.midY > list.frame.midY
    }

    /// Hittable, and not under the keyboard or the navigation bar, which XCUITest still calls hittable. A tap there lands on the
    /// bar or the keyboard, and a field never takes the keyboard: that is how typing into the host form on its side failed.
    private func place(of target: XCUIElement, id: String) -> Place {
        guard target.exists, target.isHittable else { return .belowOrHidden }
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists, target.frame.midY > keyboard.frame.minY { return .belowOrHidden }
        // Above a bar's lower edge is under the bar, or above it: on its side a field was scrolled over the sheet's bar. A button
        // of the bar is the bar's own, and a swipe down to clear it would pull the sheet away.
        let middle = target.frame.midY
        let bar = app.navigationBars.allElementsBoundByIndex.first {
            $0.isHittable && middle < $0.frame.maxY && !$0.descendants(matching: .any)[id].exists
        }
        if bar != nil { return .underBar }
        return .clear
    }

    /// `up` shows what is further down. A swipe moves about a screen, and on its side that is more than shows of a form, so once
    /// the control has been seen a short drag is used. So it is with a keyboard up, as a swipe in the middle of the form, under
    /// the keyboard, moves nothing. The drag starts just before the rows: its press on a row once chose Password, and the key row
    /// went away. Nearer the edge, on its side, is the safe area, where a drag scrolls nothing.
    private func scroll(_ list: XCUIElement, up: Bool, fine: Bool) {
        guard fine || app.keyboards.firstMatch.exists else {
            return up ? list.swipeUp(velocity: .slow) : list.swipeDown(velocity: .slow)
        }
        let row = list.cells.firstMatch
        let inset = row.exists ? row.frame.minX - list.frame.minX - 8 : 8
        let dx = max(4, inset) / max(1, list.frame.width)
        // Less than what shows between the bar and the keyboard, on its side, so that a row cannot jump from one to the other.
        let (from, to) = up ? (0.36, 0.24) : (0.24, 0.36)
        let start = list.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: from))
        start.press(forDuration: 0.05, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: to)))
    }
}

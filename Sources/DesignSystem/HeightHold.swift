import CoreGraphics
import Foundation

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Keeps hosted views at the height they had while someone writes: a software keyboard is up, or a view that takes text has the
/// keys. A `PlatformViewHost` given one does not shrink its view while it holds: the view stays as tall as it was, at the bottom of
/// its container, with its top out of sight, and is pushed up rather than resized as the keyboard or an input box takes room.
/// For a terminal that is its tty's size, which a program redraws on every change. Only iOS's containers honor it; a Mac has no
/// software keyboard. See `SteadyHeight` for which height is kept.
@MainActor
public final class HeightHold: NSObject {
    private let isWanted: @MainActor () -> Bool
    private var keyboardIsUp = false
    private var writers: Set<AnyHashable> = []
    private var wasOn = false
    private let containers = NSHashTable<NyaPlatformView>.weakObjects()

    /// - Parameter isWanted: asked each time, as with a hardware keyboard there is nothing to make room for and nothing to hold.
    public init(isWanted: @escaping @MainActor () -> Bool) {
        self.isWanted = isWanted
        super.init()
        #if !os(macOS)
        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(keyboardWillShow), name: UIResponder.keyboardWillShowNotification, object: nil
        )
        center.addObserver(
            self, selector: #selector(keyboardDidHide), name: UIResponder.keyboardDidHideNotification, object: nil
        )
        #endif
    }

    /// Whether views are held now.
    public var isOn: Bool { isWanted() && (keyboardIsUp || !writers.isEmpty) }

    /// A view that takes text has the keys, or is about to. Said no later than the turn of the run loop it takes them in: a layout in
    /// between, of the room its focus already took, would be kept as the height to hold.
    public func began(_ writer: AnyHashable) {
        writers.insert(writer)
        reconsider()
    }

    public func ended(_ writer: AnyHashable) {
        writers.remove(writer)
        reconsider()
    }

    func watch(_ container: NyaPlatformView) {
        containers.add(container)
    }

    /// Lays the containers out again when the hold lets go, so that a view held taller takes its container's size. A change is only
    /// asked for: one that comes and goes within the same turn of the run loop, as when the keys go from one view to another, is
    /// never laid out.
    private func reconsider() {
        let holds = isOn
        guard holds != wasOn else { return }
        wasOn = holds
        for container in containers.allObjects {
            #if os(macOS)
            container.needsLayout = true
            #else
            container.setNeedsLayout()
            #endif
        }
    }

    #if !os(macOS)
    /// Up until it is all the way down: through its animation the view is still held, and takes its room back at the end.
    @objc private func keyboardWillShow() {
        keyboardIsUp = true
        reconsider()
    }

    @objc private func keyboardDidHide() {
        keyboardIsUp = false
        reconsider()
    }
    #endif
}

/// Where a held view goes in its container. While the hold is off it fills the container, and that size is the one kept. While it is
/// on and the container is shorter at the same width, the view keeps the kept height, at the container's bottom, so that its last
/// rows stay in sight just above what took the room. A container at another width, as on a turned screen, or one at least as tall,
/// is filled as usual.
struct SteadyHeight {
    private(set) var kept: CGSize?

    mutating func frame(in bounds: CGRect, holding: Bool) -> CGRect {
        guard holding else {
            kept = bounds.size
            return bounds
        }
        guard let kept, kept.width == bounds.width, kept.height > bounds.height else { return bounds }
        return CGRect(x: bounds.minX, y: bounds.maxY - kept.height, width: bounds.width, height: kept.height)
    }
}

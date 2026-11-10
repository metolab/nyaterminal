import ObjectiveC
import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Shows a platform view that someone else owns and keeps. Taking the view away from here does not end it, so it can come
/// back later or move to another place on screen with what it holds.
///
/// SwiftUI can make a new container for the same view before it dismantles the old one, and update the old one in between. Each
/// taking the view in turn left it in the old one, which was then dismantled, and the view in no window: a terminal that never got a
/// size, and never went live. So the newest container holds it, an older one never takes it back, and when the holder goes, the view
/// goes to the newest one left.
public struct PlatformViewHost {
    private let view: NyaPlatformView
    private let hold: HeightHold?

    /// - Parameter hold: keeps the view's height while someone writes, on iOS. See `HeightHold`.
    public init(view: NyaPlatformView, hold: HeightHold? = nil) {
        self.view = view
        self.hold = hold
    }

    @MainActor
    fileprivate func adopt(by container: NyaPlatformView) {
        HostContainers.of(view).add(container)
        HostContainers.setHosted(view, by: container)
        Self.place(view, in: container)
    }

    /// The same container asked to show another view, as when one screen goes from one pane to the next without SwiftUI making
    /// a new container. The view it had is let go as if the container were dismantled, and the new one adopted, so that the
    /// old one cannot stay on screen, with the keyboard, under the new one's name.
    @MainActor
    fileprivate func refresh(_ container: NyaPlatformView) {
        let previous = HostContainers.hosted(by: container)
        if previous !== view {
            if let previous { Self.release(previous, from: container) }
            adopt(by: container)
            return
        }
        guard HostContainers.of(view).newest === container else { return }
        Self.place(view, in: container)
    }

    @MainActor
    fileprivate static func release(from container: NyaPlatformView) {
        guard let view = HostContainers.hosted(by: container) else { return }
        release(view, from: container)
    }

    @MainActor
    private static func release(_ view: NyaPlatformView, from container: NyaPlatformView) {
        let containers = HostContainers.of(view)
        containers.remove(container)
        HostContainers.setHosted(nil, by: container)
        if let next = containers.newest {
            place(view, in: next)
        } else if view.superview === container {
            view.removeFromSuperview()
        }
    }

    @MainActor
    /// Moving a view out of its window takes the keyboard from it, so a view that had it gets it back: closing a split re-hosts the pane
    /// that is left, which is the one being typed into.
    private static func place(_ view: NyaPlatformView, in container: NyaPlatformView) {
        guard view.superview !== container else { return }
        #if os(macOS)
        let hadKeyboard = view.window?.firstResponder === view
        #else
        let hadKeyboard = view.isFirstResponder
        #endif
        view.removeFromSuperview()
        view.frame = container.bounds
        #if os(macOS)
        view.autoresizingMask = [.width, .height]
        #else
        // A held view is placed by its container, and only there: resized on the way, it would shrink before being held.
        let isHeld = (container as? HostContainerView)?.hold != nil
        view.autoresizingMask = isHeld ? [] : [.flexibleWidth, .flexibleHeight]
        if isHeld { container.setNeedsLayout() }
        #endif
        container.addSubview(view)
        guard hadKeyboard else { return }
        #if os(macOS)
        container.window?.makeFirstResponder(view)
        #else
        view.becomeFirstResponder()
        #endif
    }
}

/// The containers a hosted view has, oldest first, kept on the view itself.
@MainActor
private final class HostContainers {
    private var containers: [WeakContainer] = []
    /// Only its address is used, as the key of the associated object.
    private static let key = UnsafeRawPointer(UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1))

    private struct WeakContainer {
        weak var value: NyaPlatformView?
    }

    static func of(_ view: NyaPlatformView) -> HostContainers {
        if let existing = objc_getAssociatedObject(view, key) as? HostContainers { return existing }
        let made = HostContainers()
        objc_setAssociatedObject(view, key, made, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return made
    }

    var newest: NyaPlatformView? { containers.last { $0.value != nil }?.value }

    /// Which view a container was made or last asked to show. Kept on the container, weakly.
    private static let hostedKey = UnsafeRawPointer(UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1))

    private final class HostedBox {
        weak var view: NyaPlatformView?
    }

    static func hosted(by container: NyaPlatformView) -> NyaPlatformView? {
        (objc_getAssociatedObject(container, hostedKey) as? HostedBox)?.view
    }

    static func setHosted(_ view: NyaPlatformView?, by container: NyaPlatformView) {
        let box = HostedBox()
        box.view = view
        objc_setAssociatedObject(container, hostedKey, view == nil ? nil : box, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    func add(_ container: NyaPlatformView) {
        remove(container)
        containers.append(WeakContainer(value: container))
    }

    func remove(_ container: NyaPlatformView) {
        containers.removeAll { $0.value == nil || $0.value === container }
    }
}

#if os(macOS)
extension PlatformViewHost: NSViewRepresentable {
    public func makeNSView(context: Context) -> NSView {
        let container = NSView()
        adopt(by: container)
        return container
    }

    public func updateNSView(_ container: NSView, context: Context) {
        refresh(container)
    }

    public static func dismantleNSView(_ container: NSView, coordinator: ()) {
        release(from: container)
    }
}
#else
extension PlatformViewHost: UIViewRepresentable {
    public func makeUIView(context: Context) -> UIView {
        let container = HostContainerView(hold: hold)
        adopt(by: container)
        return container
    }

    public func updateUIView(_ container: UIView, context: Context) {
        refresh(container)
    }

    public static func dismantleUIView(_ container: UIView, coordinator: ()) {
        release(from: container)
    }
}

/// The container on iOS. Given a hold, it places its view itself, as `SteadyHeight` says, and cuts off what is held past its top.
final class HostContainerView: UIView {
    let hold: HeightHold?
    private var steady = SteadyHeight()

    init(hold: HeightHold?) {
        self.hold = hold
        super.init(frame: .zero)
        hold?.watch(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let hold, let view = HostContainers.hosted(by: self), view.superview === self else { return }
        let frame = steady.frame(in: bounds, holding: hold.isOn)
        if view.frame != frame { view.frame = frame }
        clipsToBounds = frame != bounds
    }
}
#endif

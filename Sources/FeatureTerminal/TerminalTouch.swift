#if canImport(UIKit)
import UIKit

/// libghostty's accessory bar, with a paste button and the input box's button at its end. Its own paste key pastes through
/// libghostty, which would send unbracketed text, and it cannot be redirected. Everything else about the bar stays libghostty's,
/// sticky modifiers included.
@MainActor
final class TerminalPasteBar: NSObject {
    private let paste: () -> Void
    private let compose: () -> Void
    private var wrapper: UIView?
    private weak var wrapped: UIView?

    init(paste: @escaping () -> Void, compose: @escaping () -> Void) {
        self.paste = paste
        self.compose = compose
    }

    func wrapping(_ bar: UIView) -> UIView {
        if let wrapper, wrapped === bar { return wrapper }
        TerminalBarKeys.compact(bar)
        let pasteButton = Self.button(
            symbol: "doc.on.clipboard", label: L10n.text("menu.paste"), identifier: "terminal.bar.paste"
        ) { [weak self] in self?.paste() }
        let composeButton = Self.button(
            symbol: "square.and.pencil", label: L10n.text("compose.switchToBox"), identifier: "terminal.bar.compose"
        ) { [weak self] in self?.compose() }
        let container = TerminalBarContainer(bar: bar, buttons: [pasteButton, composeButton])
        wrapper = container
        wrapped = bar
        return container
    }

    private static func button(
        symbol: String, label: String, identifier: String, action: @escaping () -> Void
    ) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: symbol), for: .normal)
        // The same size at every type size, as the keys beside it are.
        button.setPreferredSymbolConfiguration(UIImage.SymbolConfiguration(pointSize: 17), forImageIn: .normal)
        button.accessibilityLabel = label
        button.accessibilityIdentifier = identifier
        button.addAction(UIAction { _ in action() }, for: .primaryActionTriggered)
        return button
    }
}

/// libghostty's keys, a little smaller than it draws them, so that more fit on a phone's width. Its bar has no setting for their size,
/// so this finds them by what they are, round buttons of a fixed size in a stack, and changes only what it finds: a later libghostty
/// laid out another way keeps its own.
@MainActor
enum TerminalBarKeys {
    /// libghostty's key, and ours.
    static let drawnSize: CGFloat = 36
    static let size: CGFloat = 31
    static let spacing: CGFloat = 6

    static func compact(_ bar: UIView) {
        for stack in descendants(of: bar).compactMap({ $0 as? UIStackView }) where stack.axis == .horizontal {
            stack.spacing = spacing
            for button in stack.arrangedSubviews.compactMap({ $0 as? UIButton }) {
                let sized = button.constraints.filter { $0.firstItem === button && $0.constant == drawnSize }
                for constraint in sized {
                    constraint.constant = size
                }
                button.layer.cornerRadius = size / 2
                button.setPreferredSymbolConfiguration(
                    UIImage.SymbolConfiguration(pointSize: 13, weight: .medium), forImageIn: .normal
                )
            }
        }
    }

    private static func descendants(of view: UIView) -> [UIView] {
        view.subviews + view.subviews.flatMap(descendants(of:))
    }
}

/// libghostty's bar with its buttons after it, each in a circle of the bar's own glass and centred on the bar's capsule. libghostty
/// floats its capsule at the top of a taller bar on iOS 26, so the buttons are placed by the capsule, not by the bar's height:
/// centred on the bar, they sat below the keys.
private final class TerminalBarContainer: UIView {
    private let bar: UIView
    /// libghostty's capsule: 52 points from the bar's top, on every version.
    static let capsuleHeight: CGFloat = 52
    static let margin: CGFloat = 8
    static let gap: CGFloat = 6

    init(bar: UIView, buttons: [UIButton]) {
        self.bar = bar
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: bar.intrinsicContentSize.height))
        autoresizingMask = .flexibleHeight
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        var constraints = [
            bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.topAnchor.constraint(equalTo: topAnchor),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor)
        ]
        let side = Self.capsuleHeight
        var previous = bar.trailingAnchor
        for (index, button) in buttons.enumerated() {
            let circle = Self.circle()
            for view in [circle, button] as [UIView] {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
            }
            constraints += [
                circle.leadingAnchor.constraint(equalTo: previous, constant: index == 0 ? 0 : Self.gap),
                circle.widthAnchor.constraint(equalToConstant: side),
                circle.heightAnchor.constraint(equalToConstant: side),
                circle.centerYAnchor.constraint(equalTo: topAnchor, constant: side / 2),
                button.leadingAnchor.constraint(equalTo: circle.leadingAnchor),
                button.trailingAnchor.constraint(equalTo: circle.trailingAnchor),
                button.topAnchor.constraint(equalTo: circle.topAnchor),
                button.bottomAnchor.constraint(equalTo: circle.bottomAnchor)
            ]
            previous = circle.trailingAnchor
        }
        constraints.append(previous.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -Self.margin))
        NSLayoutConstraint.activate(constraints)
    }

    /// The bar's glass on iOS 26, its material before.
    private static func circle() -> UIVisualEffectView {
        let effect: UIVisualEffect
        if #available(iOS 26.0, *) {
            let glass = UIGlassEffect(style: .regular)
            glass.isInteractive = true
            effect = glass
        } else {
            effect = UIBlurEffect(style: .systemUltraThinMaterial)
        }
        let view = UIVisualEffectView(effect: effect)
        view.clipsToBounds = true
        view.layer.cornerCurve = .continuous
        view.layer.cornerRadius = capsuleHeight / 2
        return view
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: bar.intrinsicContentSize.height)
    }
}

/// A finger, or a trackpad on an iPad, moving the server's scrollback. libghostty's own recognizers scroll a local history
/// that does not exist here, see `TerminalSurfaceView`.
@MainActor
final class TerminalTouchScroller: NSObject, UIGestureRecognizerDelegate {
    var accumulator = ScrollAccumulator()
    private weak var view: UIView?
    private let scrolled: (Double) -> Void
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(handle(_:)))
    private var momentum: CADisplayLink?
    private var velocity: Double = 0

    init(view: UIView, scrolled: @escaping (Double) -> Void) {
        self.view = view
        self.scrolled = scrolled
    }

    func install() {
        pan.maximumNumberOfTouches = 1
        pan.allowedScrollTypesMask = [.continuous, .discrete]
        pan.cancelsTouchesInView = false
        pan.delegate = self
        view?.addGestureRecognizer(pan)
    }

    func owns(_ recognizer: UIGestureRecognizer) -> Bool { recognizer === pan }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        other is UIPinchGestureRecognizer
    }

    @objc private func handle(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            stopMomentum()
            accumulator.reset()
        case .changed:
            let moved = gesture.translation(in: view).y
            gesture.setTranslation(.zero, in: view)
            scrolled(moved)
        case .ended:
            startMomentum(velocity: gesture.velocity(in: view).y)
        default:
            stopMomentum()
        }
    }

    private func startMomentum(velocity: Double) {
        guard abs(velocity) > 100 else { return }
        self.velocity = velocity
        let link = CADisplayLink(target: self, selector: #selector(momentumFrame(_:)))
        link.add(to: .main, forMode: .common)
        momentum = link
    }

    @objc private func momentumFrame(_ link: CADisplayLink) {
        let elapsed = link.targetTimestamp - link.timestamp
        velocity *= pow(0.92, elapsed * 60)
        guard abs(velocity) > 50 else {
            stopMomentum()
            return
        }
        scrolled(velocity * elapsed)
    }

    private func stopMomentum() {
        momentum?.invalidate()
        momentum = nil
    }
}

/// libghostty's long-press menus, with its paste going through the seam (its own pastes unbracketed text), and Open Link or Show
/// in Files first when there is a link or a path under the finger.
@MainActor
enum TerminalTouchMenu {
    static func items(
        _ items: [UIMenuElement], link: TerminalLink?, events: TerminalRendererEvents, paste: @escaping () -> Void
    ) -> [UIMenuElement] {
        var routed = items.map { element -> UIMenuElement in
            guard let action = element as? UIAction, action.identifier.rawValue == "terminal.paste" else {
                return element
            }
            return UIAction(title: action.title, image: action.image, identifier: action.identifier) { _ in paste() }
        }
        switch link {
        case .web(let url):
            routed.insert(UIAction(title: L10n.text("menu.openLink")) { _ in events.onOpenURL(url) }, at: 0)
        case .path(let path):
            routed.insert(UIAction(title: L10n.text("menu.showInFiles")) { _ in events.onOpenPath(path) }, at: 0)
        case nil: break
        }
        return routed
    }
}

/// A tap, for applications that track the mouse. The server drops it for those that do not. libghostty's own handling of
/// the same tap goes on as well, see `TerminalSurfaceView.toggleSoftwareKeyboard`.
@MainActor
final class TerminalTouchClicker: NSObject, UIGestureRecognizerDelegate {
    private weak var view: UIView?
    private let tapped: (CGPoint) -> Void
    private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(handle(_:)))

    init(view: UIView, tapped: @escaping (CGPoint) -> Void) {
        self.view = view
        self.tapped = tapped
    }

    func install() {
        tap.cancelsTouchesInView = false
        tap.delegate = self
        view?.addGestureRecognizer(tap)
    }

    func owns(_ recognizer: UIGestureRecognizer) -> Bool { recognizer === tap }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        true
    }

    @objc private func handle(_ gesture: UITapGestureRecognizer) {
        tapped(gesture.location(in: view))
    }
}
#endif

#if canImport(AppKit) && !canImport(UIKit)
import AppKit
import TerminalBackend

extension TerminalPointerEvent {
    /// Shift keeps a press local, as in any terminal, so that a selection is possible over an application that tracks the mouse.
    /// Command is for links.
    init?(_ action: TerminalMouseAction, _ button: TerminalMouseButton, _ event: NSEvent, cell: TerminalCell?) {
        guard event.modifierFlags.isDisjoint(with: [.shift, .command]), let cell else { return nil }
        var modifiers: TerminalMouseModifiers = []
        if event.modifierFlags.contains(.control) { modifiers.insert(.control) }
        if event.modifierFlags.contains(.option) { modifiers.insert(.alt) }
        self.init(action: action, button: button, cell: cell, modifiers: modifiers)
    }
}

/// Where one left press on a Mac goes, decided as it starts, so that its drag and release follow it whatever the keys or the pane
/// do meanwhile. One that `TerminalPointerEvent` would send, with no Shift or Command, is the program's alone where
/// `programTakesPlainDrags`: libghostty, which would start a selection, or a word's or a line's on a second or third click, does not
/// see it, and Option is the program's too, as in Ghostty over a program that tracks the mouse: Shift-Option still makes a block.
/// The view then takes the focus itself, as libghostty's press would. A selection left from before is cleared by giving libghostty
/// the press as a click, since libghostty has no action that clears one. Only then, so that a double click to the program is not
/// libghostty's too; one within libghostty's interval of a Shift press there could still be, and select a word. See "Selection over Claude Code on this Mac" in docs/ARCHITECTURE.md.
struct TerminalLeftPress {
    enum Route: Equatable {
        case libghostty, program, programAfterClearing
    }

    private(set) var route = Route.libghostty

    /// Whether libghostty sees the press under way, and so its drag and release.
    var isLibghostty: Bool { route == .libghostty }

    @MainActor
    mutating func begin(
        _ event: NSEvent, cell: TerminalCell?, hasSelection: Bool, events: TerminalRendererEvents
    ) -> Route {
        route = if TerminalPointerEvent(.press, .left, event, cell: cell) == nil || !events.programTakesPlainDrags() {
            .libghostty
        } else {
            hasSelection ? .programAfterClearing : .program
        }
        return route
    }
}
#endif

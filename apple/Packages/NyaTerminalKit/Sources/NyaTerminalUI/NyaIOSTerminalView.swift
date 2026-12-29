#if canImport(UIKit)
import GhosttyTerminal
import UIKit

/// iOS `TerminalView` subclass adding Safari-style long-press link highlighting (without web
/// preview) and a native context menu ("Open Link" / "Copy Link" / "Share…") for OSC 8 links,
/// soft-wrapped URLs, and hard-wrapped TUI URLs.
///
/// Non-link long presses fall straight through to `UITerminalView`'s standard touch menu
/// (Paste / Select / Select All).
@MainActor
public final class NyaIOSTerminalView: TerminalView {
    /// Resolves a link (and all of its multi-line cell spans) at the given viewport cell.
    var onProbeLinkAtPoint: (
        (
            _ cell: TerminalViewportCell,
            _ grid: TerminalViewportGridGeometry,
            _ viewportLines: [String]
        ) -> TerminalDetectedLink?
    )?
    /// Reads the visible viewport text rows (one string per row).
    var onReadViewportLines: (() -> [String])?
    /// Invoked when the user picks "Open Link" / "Open File" from the context menu.
    var onOpenDetectedLink: ((TerminalDetectedLink) -> Void)?
    /// Fires whenever this terminal surface becomes or resigns first responder (direct keyboard active).
    var onDirectFocusChanged: ((Bool) -> Void)?
    /// Fires when the user asks to switch back to the bottom compose box (via accessory ✎ or ⇧⌘E).
    var onRequestCompose: (() -> Void)?
    /// Fires when the user touches the terminal (cancels scroll restore & acks agent WITHOUT stealing PTY control).
    var onTouchDown: (() -> Void)?
    /// Fires on confirmed user interaction (tap / direct typing) that claims PTY ownership.
    var onUserInteraction: (() -> Void)?
    /// Zero-prompt check of whether clipboard contains files/images handled by smart paste.
    var onCanSmartPaste: (() -> Bool)?
    /// Returns `true` if clipboard contained files/images handled natively via remote upload;
    /// `false` delegates to Ghostty's native paste.
    var onSmartPaste: (() -> Bool)?
    /// Hardware keyboard `⇧⌘V`: explicitly pastes clipboard files/images even if plain text is also present.
    var onForcePasteFileOrImage: (() -> Void)?
    /// Keeps the terminal's height steady while the software keyboard is active.
    var heightHold: TerminalHeightHold?

    private static let linkMenuIdentifier = "nya.terminal.link" as NSString
    private var surfaceWriter: AnyHashable { ObjectIdentifier(self) }
    private lazy var pasteBar = TerminalPasteBar(
        paste: { [weak self] in self?.paste(nil) },
        compose: { [weak self] in self?.onRequestCompose?() }
    )
    private lazy var keyboardReturn = KeyboardReturnWatch(view: self)

    private struct CachedGrid {
        let bounds: CGRect
        let geometry: TerminalViewportGridGeometry
    }

    private struct ActiveLinkContext {
        let link: TerminalDetectedLink
        let highlightRects: [CGRect]
        let boundingRect: CGRect
        let previewFrame: CGRect
        var highlightView: NyaLinkHighlightPreviewView?

        var localHighlightRects: [CGRect] {
            highlightRects.map { rect in
                rect.offsetBy(dx: -previewFrame.minX, dy: -previewFrame.minY)
            }
        }
    }

    private var cachedGrid: CachedGrid?
    private var latestViewport: InMemoryTerminalViewport?
    private var activeLinkContext: ActiveLinkContext?

    public func updateViewportMetrics(_ viewport: InMemoryTerminalViewport) {
        latestViewport = viewport
        cachedGrid = nil
    }

    public func invalidateCachedGridGeometry() {
        cachedGrid = nil
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        _ = keyboardReturn
        // Terminal font size strictly follows Settings; remove UITerminalView's pinch-to-zoom gesture.
        for recognizer in gestureRecognizers ?? [] where recognizer is UIPinchGestureRecognizer {
            removeGestureRecognizer(recognizer)
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func addGestureRecognizer(_ gestureRecognizer: UIGestureRecognizer) {
        if gestureRecognizer is UIPinchGestureRecognizer {
            return
        }
        super.addGestureRecognizer(gestureRecognizer)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        if let cached = cachedGrid, cached.bounds != bounds {
            cachedGrid = nil
        }
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            clearActiveLinkContext()
            heightHold?.endedSurface(surfaceWriter)
            onDirectFocusChanged?(false)
        }
    }

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // Do NOT call `onUserInteraction` for direct finger touches: scroll drags and swipe-back
        // gestures begin with `touchesBegan` and must never steal Mac PTY ownership.
        // Indirect pointer clicks (iPad trackpad / mouse) are explicit clicks and claim immediately.
        onTouchDown?()
        if touches.contains(where: { $0.type == .indirectPointer }) {
            onUserInteraction?()
        }
        super.touchesBegan(touches, with: event)
    }

    /// A tap on the terminal sends a mouse click first (inside `UITerminalView`), then invokes this
    /// hook. Per user requirements and legacy iOS behavior, tapping the terminal NEVER pops up the
    /// software keyboard; if any keyboard (compose box or direct terminal) is currently open, it
    /// puts it away cleanly unless within the foreground-return grace window.
    public override func toggleSoftwareKeyboard() {
        if !keyboardReturn.holdsTap {
            window?.endEditing(true)
        }
        onUserInteraction?()
    }

    /// Explicitly grants direct keyboard focus to the terminal surface (invoked only by the
    /// bottom compose bar's `⌨` keyboard button or `⇧⌘E`).
    @discardableResult
    public func focusForTyping() -> Bool {
        guard window != nil, acquireProgrammaticFocus() else { return false }
        onUserInteraction?()
        return true
    }

    @discardableResult
    public override func becomeFirstResponder() -> Bool {
        // Tell heightHold BEFORE `super.becomeFirstResponder()` so a handoff from the compose box
        // never drops the hold between resign and become.
        heightHold?.beganSurface(surfaceWriter)
        let ok = super.becomeFirstResponder()
        if ok {
            onDirectFocusChanged?(true)
        } else if !isFirstResponder {
            heightHold?.endedSurface(surfaceWriter)
        }
        return ok
    }

    @discardableResult
    public override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            heightHold?.endedSurface(surfaceWriter)
            onDirectFocusChanged?(false)
        }
        return ok
    }

    public override var inputAccessoryView: UIView? {
        guard let bar = super.inputAccessoryView else { return nil }
        return pasteBar.wrapping(bar)
    }

    public override var keyCommands: [UIKeyCommand]? {
        let compose = UIKeyCommand(
            title: "Write in Input Box",
            action: #selector(composeKeyCommand),
            input: "e",
            modifierFlags: [.command, .shift]
        )
        compose.wantsPriorityOverSystemBehavior = true
        let pasteFileOrImage = UIKeyCommand(
            title: "Paste File or Image",
            action: #selector(forcePasteFileOrImageKeyCommand),
            input: "v",
            modifierFlags: [.command, .shift]
        )
        pasteFileOrImage.wantsPriorityOverSystemBehavior = true
        return (super.keyCommands ?? []) + [compose, pasteFileOrImage]
    }

    @objc private func composeKeyCommand() {
        onRequestCompose?()
    }

    @objc private func forcePasteFileOrImageKeyCommand() {
        if let onForcePasteFileOrImage {
            onForcePasteFileOrImage()
        } else {
            paste(nil)
        }
    }

    public override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), onCanSmartPaste?() == true {
            return true
        }
        return super.canPerformAction(action, withSender: sender)
    }

    @IBAction public override func paste(_ sender: Any?) {
        if onSmartPaste?() == true {
            return
        }
        super.paste(sender)
    }

    public override func touchMenuItems(for context: TerminalTouchMenuContext) -> [UIMenuElement] {
        reroutePasteAction(in: super.touchMenuItems(for: context))
    }

    public override func touchSelectionMenuItems(
        for context: TerminalTouchSelectionMenuContext
    ) -> [UIMenuElement] {
        reroutePasteAction(in: super.touchSelectionMenuItems(for: context))
    }

    private func reroutePasteAction(in items: [UIMenuElement]) -> [UIMenuElement] {
        var foundPaste = false
        var mapped = items.map { element -> UIMenuElement in
            guard let action = element as? UIAction,
                  action.identifier.rawValue == "terminal.paste"
            else {
                return element
            }
            foundPaste = true
            return UIAction(title: action.title, image: action.image, identifier: action.identifier) { [weak self] _ in
                self?.paste(nil)
            }
        }
        if !foundPaste, onCanSmartPaste?() == true {
            let pasteAction = UIAction(
                title: "Paste",
                image: UIImage(systemName: "doc.on.clipboard"),
                identifier: UIAction.Identifier("terminal.paste")
            ) { [weak self] _ in
                self?.paste(nil)
            }
            mapped.insert(pasteAction, at: 0)
        }
        return mapped
    }

    public override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer is UIPinchGestureRecognizer {
            return false
        }
        // Prevent UITerminalView's 0.7s edit-menu long press from colliding once our
        // Safari-style link context menu has claimed this press.
        if gestureRecognizer is UILongPressGestureRecognizer, activeLinkContext != nil {
            return false
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    // MARK: - UIContextMenuInteractionDelegate

    public override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        clearActiveLinkContext()

        if let linkContext = detectLinkContext(at: location) {
            activeLinkContext = linkContext
            let link = linkContext.link
            let sourceRect = linkContext.boundingRect

            // `previewProvider: nil` keeps Safari's lifted link highlight effect without any
            // webpage preview card.
            return UIContextMenuConfiguration(
                identifier: Self.linkMenuIdentifier,
                previewProvider: nil
            ) { [weak self] _ in
                self?.makeLinkContextMenu(for: link, sourceRect: sourceRect)
            }
        }

        return super.contextMenuInteraction(interaction, configurationForMenuAtLocation: location)
    }

    @objc public func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configuration: UIContextMenuConfiguration,
        highlightPreviewForItemWithIdentifier identifier: any NSCopying
    ) -> UITargetedPreview? {
        guard (configuration.identifier as? NSString) == Self.linkMenuIdentifier,
              var ctx = activeLinkContext
        else {
            return nil
        }

        let previewView = makeOrReuseHighlightPreviewView(for: &ctx)
        activeLinkContext = ctx
        guard previewView.window != nil else { return nil }
        return makeTargetedPreview(for: previewView, localRects: ctx.localHighlightRects)
    }

    @objc public func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configuration: UIContextMenuConfiguration,
        dismissalPreviewForItemWithIdentifier identifier: any NSCopying
    ) -> UITargetedPreview? {
        guard (configuration.identifier as? NSString) == Self.linkMenuIdentifier,
              let ctx = activeLinkContext,
              let previewView = ctx.highlightView,
              previewView.window != nil
        else {
            return nil
        }
        return makeTargetedPreview(for: previewView, localRects: ctx.localHighlightRects)
    }

    @objc public func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        willEndFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        guard (configuration.identifier as? NSString) == Self.linkMenuIdentifier else {
            return
        }
        if let animator {
            animator.addCompletion { [weak self] in
                self?.clearActiveLinkContext()
            }
        } else {
            clearActiveLinkContext()
        }
    }

    // MARK: - Link Detection & Highlight Geometry

    private func detectLinkContext(at point: CGPoint) -> ActiveLinkContext? {
        guard let cell = viewportCell(at: point),
              let grid = resolveGridGeometry()
        else {
            return nil
        }

        let lines = onReadViewportLines?() ?? []
        guard let link = onProbeLinkAtPoint?(cell, grid, lines),
              !link.spans.isEmpty
        else {
            return nil
        }

        let rects = grid.highlightRects(
            for: link.spans,
            in: bounds,
            horizontalPadding: 4,
            verticalPadding: 2
        )
        guard !rects.isEmpty else { return nil }

        let bounding = rects.reduce(CGRect.null) { $0.union($1) }.intersection(bounds)
        guard !bounding.isNull, !bounding.isEmpty else { return nil }

        // Extra canvas margin so UIKit's `UIPreviewParameters(textLineRects:)` organic contour
        // never clips against the overlay view's own frame.
        let previewFrame = bounding.insetBy(dx: -6, dy: -6).intersection(bounds)
        guard !previewFrame.isNull, !previewFrame.isEmpty else { return nil }

        return ActiveLinkContext(
            link: link,
            highlightRects: rects,
            boundingRect: bounding,
            previewFrame: previewFrame,
            highlightView: nil
        )
    }

    /// Resolves pixel-exact viewport grid geometry (`origin`, `cellSize`, `columns`, `rows`).
    /// Prefers zero-probe computation from the cached `InMemoryTerminalViewport` metrics delivered
    /// by Ghostty's `resize` callback (using Ghostty's top-left `window-padding-x = 4`,
    /// `window-padding-y = 2` origin), falling back to binary-search probing only when metrics
    /// have not yet arrived (e.g. standalone view tests).
    private func resolveGridGeometry() -> TerminalViewportGridGeometry? {
        guard bounds.width > 4, bounds.height > 4 else { return nil }

        // `cachedGrid` is explicitly invalidated on `layoutSubviews()`, `updateViewportMetrics()`,
        // and `SharedGhosttyController.apply()`, so a matching bounds hit needs zero C-FFI probes.
        if let cached = cachedGrid, cached.bounds == bounds {
            return cached.geometry
        }

        if let vp = latestViewport,
           vp.columns >= 2,
           vp.rows >= 2,
           vp.cellWidthPixels > 0,
           vp.cellHeightPixels > 0
        {
            let scale = max(window?.screen.scale ?? traitCollection.displayScale, 1.0)
            let cols = Int(vp.columns)
            let rows = Int(vp.rows)
            let cellW = CGFloat(vp.cellWidthPixels) / scale
            let cellH = CGFloat(vp.cellHeightPixels) / scale
            // Matches `SharedGhosttyController` baseConfig (`window-padding-x = 4`, `window-padding-y = 2`,
            // default `window-padding-balance = false` top-left anchored grid).
            let origin = CGPoint(x: 4, y: 2)
            if let fastGeo = TerminalViewportGridGeometry(
                columns: cols,
                rows: rows,
                origin: origin,
                cellSize: CGSize(width: cellW, height: cellH)
            ), isGridTightlyAligned(fastGeo) {
                cachedGrid = CachedGrid(bounds: bounds, geometry: fastGeo)
                return fastGeo
            }
        }

        guard let bottomRight = viewportCell(
            at: CGPoint(x: bounds.maxX - 0.5, y: bounds.maxY - 0.5)
        ) else {
            return nil
        }
        let columns = bottomRight.column + 1
        let rows = bottomRight.row + 1
        guard columns >= 2, rows >= 2 else { return nil }

        let midY = bounds.midY
        let midX = bounds.midX

        // Binary-search column boundaries 0|1 and (cols-2)|(cols-1) to sub-0.05pt accuracy.
        let x1 = findColumnBoundary(targetColumn: 1, minX: 0, maxX: bounds.width, probeY: midY)
        let xLast: CGFloat
        let cellW: CGFloat
        if columns > 2 {
            xLast = findColumnBoundary(
                targetColumn: columns - 1,
                minX: x1,
                maxX: bounds.width,
                probeY: midY
            )
            cellW = (xLast - x1) / CGFloat(columns - 2)
        } else {
            cellW = bounds.width / 2
        }
        let originX = max(0, x1 - cellW)

        // Binary-search row boundaries 0|1 and (rows-2)|(rows-1).
        let y1 = findRowBoundary(targetRow: 1, minY: 0, maxY: bounds.height, probeX: midX)
        let yLast: CGFloat
        let cellH: CGFloat
        if rows > 2 {
            yLast = findRowBoundary(
                targetRow: rows - 1,
                minY: y1,
                maxY: bounds.height,
                probeX: midX
            )
            cellH = (yLast - y1) / CGFloat(rows - 2)
        } else {
            cellH = bounds.height / 2
        }
        let originY = max(0, y1 - cellH)

        guard let geometry = TerminalViewportGridGeometry(
            columns: columns,
            rows: rows,
            origin: CGPoint(x: originX, y: originY),
            cellSize: CGSize(width: cellW, height: cellH)
        ) else {
            return nil
        }
        cachedGrid = CachedGrid(bounds: bounds, geometry: geometry)
        return geometry
    }

    /// Validates alignment to sub-point precision against cell boundaries (0|1) so padding drift
    /// can never silently pass a coarse cell-center check.
    private func isGridTightlyAligned(_ grid: TerminalViewportGridGeometry) -> Bool {
        let topLeft = CGPoint(x: grid.origin.x + 0.5, y: grid.origin.y + 0.5)
        let innerBottomRight = CGPoint(
            x: grid.origin.x + grid.cellSize.width - 0.5,
            y: grid.origin.y + grid.cellSize.height - 0.5
        )
        let nextCell = CGPoint(
            x: grid.origin.x + grid.cellSize.width + 0.5,
            y: grid.origin.y + grid.cellSize.height + 0.5
        )
        guard let c0 = viewportCell(at: topLeft), c0.column == 0 && c0.row == 0,
              let c0Edge = viewportCell(at: innerBottomRight), c0Edge.column == 0 && c0Edge.row == 0,
              let c1 = viewportCell(at: nextCell), c1.column == 1 && c1.row == 1,
              let cLast = viewportCell(at: CGPoint(x: bounds.maxX - 0.5, y: bounds.maxY - 0.5)),
              cLast.column == grid.columns - 1 && cLast.row == grid.rows - 1
        else {
            return false
        }
        return true
    }

    private func findColumnBoundary(
        targetColumn: Int,
        minX: CGFloat,
        maxX: CGFloat,
        probeY: CGFloat
    ) -> CGFloat {
        var lo = minX
        var hi = maxX
        for _ in 0..<14 {
            let mid = (lo + hi) * 0.5
            let col = viewportCell(at: CGPoint(x: mid, y: probeY))?.column ?? 0
            if col >= targetColumn {
                hi = mid
            } else {
                lo = mid
            }
        }
        return hi
    }

    private func findRowBoundary(
        targetRow: Int,
        minY: CGFloat,
        maxY: CGFloat,
        probeX: CGFloat
    ) -> CGFloat {
        var lo = minY
        var hi = maxY
        for _ in 0..<14 {
            let mid = (lo + hi) * 0.5
            let row = viewportCell(at: CGPoint(x: probeX, y: mid))?.row ?? 0
            if row >= targetRow {
                hi = mid
            } else {
                lo = mid
            }
        }
        return hi
    }

    // MARK: - Targeted Highlight Preview & Menu

    private func makeOrReuseHighlightPreviewView(
        for ctx: inout ActiveLinkContext
    ) -> NyaLinkHighlightPreviewView {
        if let existing = ctx.highlightView, existing.superview === self {
            return existing
        }
        // Snapshot the live Metal terminal BEFORE inserting the highlight overlay subview,
        // then crop tightly to `previewFrame` so we never retain a full-screen GPU bitmap.
        let fullSnapshot = snapshotImage()
        let croppedSnapshot = fullSnapshot.flatMap { Self.cropImage($0, to: ctx.previewFrame) }
        let localRects = ctx.localHighlightRects
        let contour = makePreviewParameters(for: localRects).visiblePath
        let previewView = NyaLinkHighlightPreviewView(
            frame: ctx.previewFrame,
            croppedSnapshot: croppedSnapshot,
            localLineRects: localRects,
            contourPath: contour,
            accentColor: tintColor ?? .systemBlue
        )
        addSubview(previewView)
        ctx.highlightView = previewView
        return previewView
    }

    private static func cropImage(_ image: UIImage, to rectInPoints: CGRect) -> UIImage? {
        guard let cgImage = image.cgImage else { return image }
        let scale = image.scale
        let pixelRect = CGRect(
            x: (rectInPoints.minX * scale).rounded(.down),
            y: (rectInPoints.minY * scale).rounded(.down),
            width: (rectInPoints.width * scale).rounded(.up),
            height: (rectInPoints.height * scale).rounded(.up)
        ).intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        guard !pixelRect.isNull, !pixelRect.isEmpty,
              let cropped = cgImage.cropping(to: pixelRect)
        else { return nil }
        return UIImage(cgImage: cropped, scale: scale, orientation: image.imageOrientation)
    }

    private func makePreviewParameters(for localRects: [CGRect]) -> UIPreviewParameters {
        let params: UIPreviewParameters
        if localRects.count == 1 {
            params = UIPreviewParameters()
            params.visiblePath = UIBezierPath(
                roundedRect: localRects[0],
                cornerRadius: 6
            )
        } else {
            // Native UIKit multi-line Safari link lift contour (smooth outer & inner corners).
            params = UIPreviewParameters(textLineRects: localRects.map { NSValue(cgRect: $0) })
        }
        params.backgroundColor = .clear
        return params
    }

    private func makeTargetedPreview(
        for previewView: UIView,
        localRects: [CGRect]
    ) -> UITargetedPreview {
        let params = makePreviewParameters(for: localRects)
        return UITargetedPreview(view: previewView, parameters: params)
    }

    private func makeLinkContextMenu(
        for link: TerminalDetectedLink,
        sourceRect: CGRect
    ) -> UIMenu {
        var actions: [UIMenuElement] = []

        let openTitle = link.isExternalURL ? "Open Link" : "Open File"
        let openIconName = link.isWebURL ? "safari" : (link.isMailtoURL ? "envelope" : "doc.text")
        let openIcon = UIImage(systemName: openIconName)
        actions.append(
            UIAction(title: openTitle, image: openIcon) { [weak self] _ in
                self?.onOpenDetectedLink?(link)
            }
        )

        actions.append(
            UIAction(
                title: "Copy Link",
                image: UIImage(systemName: "doc.on.doc")
            ) { _ in
                UIPasteboard.general.string = link.url
            }
        )

        if let webURL = link.parsedWebURL {
            actions.append(
                UIAction(
                    title: "Share…",
                    image: UIImage(systemName: "square.and.arrow.up")
                ) { [weak self] _ in
                    self?.presentShareSheet(for: webURL, sourceRect: sourceRect)
                }
            )
        }

        return UIMenu(title: link.menuTitle, children: actions)
    }

    private func presentShareSheet(for url: URL, sourceRect: CGRect) {
        guard let presenter = nearestViewController() else { return }
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = activity.popoverPresentationController {
            popover.sourceView = self
            popover.sourceRect = sourceRect
        }
        presenter.present(activity, animated: true)
    }

    private func nearestViewController() -> UIViewController? {
        var responder: UIResponder? = next
        var found: UIViewController?
        while let current = responder {
            if let vc = current as? UIViewController {
                found = vc
                break
            }
            responder = current.next
        }
        var top = found ?? window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }

    private func clearActiveLinkContext() {
        activeLinkContext?.highlightView?.removeFromSuperview()
        activeLinkContext = nil
    }
}

/// Snapshot-backed highlight pill view rendered at the link's exact coordinates for UIKit's
/// Safari-style context-menu lift animation.
private final class NyaLinkHighlightPreviewView: UIView {
    private let croppedSnapshot: UIImage?
    private let localLineRects: [CGRect]
    private let contourPath: UIBezierPath?
    private let accentColor: UIColor

    init(
        frame: CGRect,
        croppedSnapshot: UIImage?,
        localLineRects: [CGRect],
        contourPath: UIBezierPath?,
        accentColor: UIColor
    ) {
        self.croppedSnapshot = croppedSnapshot
        self.localLineRects = localLineRects
        self.contourPath = contourPath
        self.accentColor = accentColor
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }

        // 1. Draw the tightly cropped Retina Metal terminal pixels aligned 1:1 with bounds.
        if let croppedSnapshot {
            croppedSnapshot.draw(in: bounds)
        }

        // 2. Apply a Safari-style translucent accent highlight wash over the link contour.
        let highlightPath: UIBezierPath
        if let contourPath {
            highlightPath = contourPath
        } else {
            let fallback = UIBezierPath()
            for lineRect in localLineRects {
                fallback.append(UIBezierPath(roundedRect: lineRect, cornerRadius: 6))
            }
            highlightPath = fallback
        }

        ctx.saveGState()
        let isDark = traitCollection.userInterfaceStyle == .dark
        let resolvedAccent = accentColor.resolvedColor(with: traitCollection)
        resolvedAccent.withAlphaComponent(isDark ? 0.24 : 0.16).setFill()
        highlightPath.fill()

        // 3. Crisp accent underline beneath each wrapped line segment of the link.
        resolvedAccent.withAlphaComponent(isDark ? 0.80 : 0.72).setFill()
        for lineRect in localLineRects {
            let underline = CGRect(
                x: lineRect.minX + 4,
                y: lineRect.maxY - 2.25,
                width: max(0, lineRect.width - 8),
                height: 1.25
            )
            UIBezierPath(roundedRect: underline, cornerRadius: 0.625).fill()
        }
        ctx.restoreGState()
    }
}

// MARK: - Legacy iOS Direct-Keyboard Accessory Wrapper (TerminalPasteBar)

/// Wraps `libghostty`'s input accessory bar with compact keys and two trailing glass/material
/// circular buttons: smart Paste (supporting remote image upload + bracketed paste) and Switch to
/// Compose Box (`✎`), matching legacy NyaTerminal's `TerminalTouch.swift`.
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
        if let wrapper, wrapped === bar {
            return wrapper
        }
        TerminalBarKeys.compact(bar)
        let pasteButton = Self.button(
            symbol: "doc.on.clipboard",
            label: "Paste",
            identifier: "terminal.bar.paste"
        ) { [weak self] in
            self?.paste()
        }
        let composeButton = Self.button(
            symbol: "square.and.pencil",
            label: "Write in Input Box",
            identifier: "terminal.bar.compose"
        ) { [weak self] in
            self?.compose()
        }
        let container = TerminalBarContainer(bar: bar, buttons: [pasteButton, composeButton])
        wrapper = container
        wrapped = bar
        return container
    }

    private static func button(
        symbol: String,
        label: String,
        identifier: String,
        action: @escaping () -> Void
    ) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: symbol), for: .normal)
        button.setPreferredSymbolConfiguration(
            UIImage.SymbolConfiguration(pointSize: 17),
            forImageIn: .normal
        )
        button.accessibilityLabel = label
        button.accessibilityIdentifier = identifier
        button.addAction(UIAction { _ in action() }, for: .primaryActionTriggered)
        return button
    }
}

@MainActor
private enum TerminalBarKeys {
    static let drawnSize: CGFloat = 36
    static let size: CGFloat = 31
    static let spacing: CGFloat = 6

    static func compact(_ bar: UIView) {
        for stack in descendants(of: bar).compactMap({ $0 as? UIStackView }) where stack.axis == .horizontal {
            stack.spacing = spacing
            for button in stack.arrangedSubviews.compactMap({ $0 as? UIButton }) {
                for constraint in button.constraints where constraint.firstItem === button && constraint.constant == drawnSize {
                    constraint.constant = size
                }
                button.layer.cornerRadius = size / 2
                button.setPreferredSymbolConfiguration(
                    UIImage.SymbolConfiguration(pointSize: 13, weight: .medium),
                    forImageIn: .normal
                )
            }
        }
    }

    private static func descendants(of view: UIView) -> [UIView] {
        view.subviews + view.subviews.flatMap(descendants(of:))
    }
}

private final class TerminalBarContainer: UIView {
    private let bar: UIView
    static let capsuleHeight: CGFloat = 52
    static let margin: CGFloat = 8
    static let gap: CGFloat = 6

    init(bar: UIView, buttons: [UIButton]) {
        self.bar = bar
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: bar.intrinsicContentSize.height))
        autoresizingMask = .flexibleHeight
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)

        var constraints: [NSLayoutConstraint] = [
            bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.topAnchor.constraint(equalTo: topAnchor),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]
        let side = Self.capsuleHeight
        var previous = bar.trailingAnchor
        for (index, button) in buttons.enumerated() {
            let circle = Self.circle()
            circle.translatesAutoresizingMaskIntoConstraints = false
            addSubview(circle)
            button.translatesAutoresizingMaskIntoConstraints = false
            circle.contentView.addSubview(button)
            constraints += [
                circle.leadingAnchor.constraint(equalTo: previous, constant: index == 0 ? 0 : Self.gap),
                circle.widthAnchor.constraint(equalToConstant: side),
                circle.heightAnchor.constraint(equalToConstant: side),
                circle.centerYAnchor.constraint(equalTo: topAnchor, constant: side / 2),
                button.leadingAnchor.constraint(equalTo: circle.contentView.leadingAnchor),
                button.trailingAnchor.constraint(equalTo: circle.contentView.trailingAnchor),
                button.topAnchor.constraint(equalTo: circle.contentView.topAnchor),
                button.bottomAnchor.constraint(equalTo: circle.contentView.bottomAnchor),
            ]
            previous = circle.trailingAnchor
        }
        constraints.append(previous.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -Self.margin))
        NSLayoutConstraint.activate(constraints)
    }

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
#endif

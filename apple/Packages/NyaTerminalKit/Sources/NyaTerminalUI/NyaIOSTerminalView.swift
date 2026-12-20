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
    /// Fires on direct user touch/focus interaction inside this terminal surface.
    var onUserInteraction: (() -> Void)?
    /// Returns `true` if clipboard contained an image handled natively via remote upload;
    /// `false` delegates to Ghostty's native paste.
    var onSmartPaste: (() -> Bool)?

    private static let linkMenuIdentifier = "nya.terminal.link" as NSString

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
    private var activeLinkContext: ActiveLinkContext?

    public override init(frame: CGRect) {
        super.init(frame: frame)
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
            onDirectFocusChanged?(false)
        }
    }

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        onUserInteraction?()
        super.touchesBegan(touches, with: event)
    }

    @discardableResult
    public override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            onDirectFocusChanged?(true)
            onUserInteraction?()
        }
        return ok
    }

    @discardableResult
    public override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            onDirectFocusChanged?(false)
        }
        return ok
    }

    @IBAction public override func paste(_ sender: Any?) {
        if onSmartPaste?() == true {
            return
        }
        super.paste(sender)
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

    /// Resolves pixel-exact viewport grid geometry (`origin`, `cellSize`, `columns`, `rows`)
    /// directly via Ghostty's own `viewportCell(at:)` mapping so highlights stay aligned across
    /// every font size, pinch zoom, padding, and device scale.
    private func resolveGridGeometry() -> TerminalViewportGridGeometry? {
        guard bounds.width > 4, bounds.height > 4 else { return nil }

        if let cached = cachedGrid, cached.bounds == bounds, isGridStillValid(cached.geometry) {
            return cached.geometry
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

    private func isGridStillValid(_ grid: TerminalViewportGridGeometry) -> Bool {
        guard let c0 = viewportCell(at: grid.center(forColumn: 0, row: 0)),
              c0.column == 0 && c0.row == 0,
              let cLast = viewportCell(at: CGPoint(x: bounds.maxX - 0.5, y: bounds.maxY - 0.5)),
              cLast.column == grid.columns - 1 && cLast.row == grid.rows - 1
        else {
            return false
        }
        if grid.columns > 1 && grid.rows > 1 {
            guard let c1 = viewportCell(at: grid.center(forColumn: 1, row: 1)),
                  c1.column == 1 && c1.row == 1
            else {
                return false
            }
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
        // Snapshot the live Metal terminal BEFORE inserting the highlight overlay subview.
        let snapshot = snapshotImage()
        let localRects = ctx.localHighlightRects
        let contour = makePreviewParameters(for: localRects).visiblePath
        let previewView = NyaLinkHighlightPreviewView(
            frame: ctx.previewFrame,
            snapshot: snapshot,
            terminalBounds: bounds,
            localLineRects: localRects,
            contourPath: contour,
            accentColor: tintColor ?? .systemBlue
        )
        addSubview(previewView)
        ctx.highlightView = previewView
        return previewView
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
        while let current = responder {
            if let vc = current as? UIViewController {
                return vc
            }
            responder = current.next
        }
        return window?.rootViewController
    }

    private func clearActiveLinkContext() {
        activeLinkContext?.highlightView?.removeFromSuperview()
        activeLinkContext = nil
    }
}

/// Snapshot-backed highlight pill view rendered at the link's exact coordinates for UIKit's
/// Safari-style context-menu lift animation.
private final class NyaLinkHighlightPreviewView: UIView {
    private let snapshot: UIImage?
    private let terminalBounds: CGRect
    private let localLineRects: [CGRect]
    private let contourPath: UIBezierPath?
    private let accentColor: UIColor

    init(
        frame: CGRect,
        snapshot: UIImage?,
        terminalBounds: CGRect,
        localLineRects: [CGRect],
        contourPath: UIBezierPath?,
        accentColor: UIColor
    ) {
        self.snapshot = snapshot
        self.terminalBounds = terminalBounds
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

        // 1. Draw the crisp Retina Metal terminal pixels aligned 1:1 across the full overlay
        // bounds so UIKit's `UIPreviewParameters(textLineRects:)` contour never reveals an
        // empty fringe even where UIKit expands its rounded corners.
        if let snapshot {
            let drawRect = CGRect(
                x: -frame.minX,
                y: -frame.minY,
                width: terminalBounds.width,
                height: terminalBounds.height
            )
            snapshot.draw(in: drawRect)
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
#endif

import NyaCore
import SwiftUI
import WebKit

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Full-featured built-in Image Preview pane:
/// - Smooth zoom (pinch, mouse wheel / ⌘-scroll, double-click Fit ↔ 100%, +/-/Fit/1:1 controls, 10%–1600%)
/// - Smooth ±90° rotation & horizontal flip
/// - Click-and-drag panning with native openHand / closedHand cursor
/// - Animated GIF / WebP playback + crisp vector SVG rendering
/// - Transparency checkerboard strictly under image bounds
/// - Hover previous/next navigation chevrons & floating bottom control pill
struct ImagePreviewPane: View {
    @Bindable var session: PreviewSession
    let content: ImagePreviewContent

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHoveringCanvas = false
    @State private var hoveredSide: String?

    private var stageBackground: Color {
        colorScheme == .dark
            ? Color(red: 0x14 / 255.0, green: 0x16 / 255.0, blue: 0x1A / 255.0)
            : Color(red: 0xEC / 255.0, green: 0xEC / 255.0, blue: 0xED / 255.0)
    }

    var body: some View {
        ZStack {
            stageBackground

            #if canImport(AppKit)
            if content.isSVG {
                SVGPreviewCanvas(
                    url: content.localURL,
                    transform: $session.imageTransform
                )
            } else {
                MacInteractiveImageCanvas(
                    url: content.localURL,
                    metadata: content.metadata,
                    isDark: colorScheme == .dark,
                    transform: $session.imageTransform
                )
            }
            #else
            IOSInteractiveImageCanvas(
                url: content.localURL,
                isSVG: content.isSVG,
                transform: $session.imageTransform
            )
            #endif

            // Floating left/right previous/next edge chevrons on hover
            if session.canGoPrevious || session.canGoNext {
                HStack {
                    if session.canGoPrevious {
                        edgeNavButton(direction: "prev", systemName: "chevron.left") {
                            session.goPrevious()
                        }
                    } else {
                        Color.clear.frame(width: 44, height: 44)
                    }
                    Spacer()
                    if session.canGoNext {
                        edgeNavButton(direction: "next", systemName: "chevron.right") {
                            session.goNext()
                        }
                    } else {
                        Color.clear.frame(width: 44, height: 44)
                    }
                }
                .padding(.horizontal, 14)
                .opacity(isHoveringCanvas ? 1 : 0.25)
                .animation(.easeOut(duration: 0.16), value: isHoveringCanvas)
            }

            // Floating bottom image control bar (Zoom, Fit, 1:1, Rotate L/R, Flip, Reset, Info)
            VStack {
                Spacer()
                imageControlPill
                    .padding(.bottom, 14)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onHover { isHoveringCanvas = $0 }
    }

    private func edgeNavButton(direction: String, systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 36, height: 36)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(.separator.opacity(0.4), lineWidth: 0.5))
                .scaleEffect(hoveredSide == direction ? 1.08 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hoveredSide = inside ? direction : (hoveredSide == direction ? nil : hoveredSide)
        }
    }

    private var imageControlPill: some View {
        HStack(spacing: 4) {
            pillButton("minus.magnifyingglass", help: "Zoom Out (⌘-)") {
                withAnimation(.easeOut(duration: 0.12)) {
                    session.imageTransform.zoom(by: 1.0 / 1.25)
                }
            }

            Menu {
                Button("Fit to Window (⌘0)") {
                    withAnimation(.easeOut(duration: 0.15)) {
                        session.imageTransform.fitToWindow()
                    }
                }
                Divider()
                ForEach([25, 50, 100, 150, 200, 400], id: \.self) { pct in
                    Button("\(pct)%") {
                        withAnimation(.easeOut(duration: 0.15)) {
                            session.imageTransform.setScale(CGFloat(pct) / 100.0)
                        }
                    }
                }
            } label: {
                Text(zoomDisplayText)
                    .font(.caption.monospacedDigit().weight(.medium))
                    .frame(minWidth: 46)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            .focusEffectDisabled()
            #endif
            .menuIndicator(.hidden)

            pillButton("plus.magnifyingglass", help: "Zoom In (⌘+)") {
                withAnimation(.easeOut(duration: 0.12)) {
                    session.imageTransform.zoom(by: 1.25)
                }
            }

            Divider().frame(height: 14).padding(.horizontal, 2)

            pillButton(
                session.imageTransform.isFitMode ? "1.square" : "arrow.up.left.and.arrow.down.right",
                help: session.imageTransform.isFitMode ? "Actual Size (⌘1)" : "Fit to Window (⌘0)"
            ) {
                withAnimation(.easeOut(duration: 0.15)) {
                    if session.imageTransform.isFitMode {
                        session.imageTransform.setScale(1.0)
                    } else {
                        session.imageTransform.fitToWindow()
                    }
                }
            }

            Divider().frame(height: 14).padding(.horizontal, 2)

            pillButton("rotate.left", help: "Rotate Left ([)") {
                withAnimation(.snappy(duration: 0.18)) {
                    session.imageTransform.rotateCounterClockwise()
                }
            }

            pillButton("rotate.right", help: "Rotate Right (])") {
                withAnimation(.snappy(duration: 0.18)) {
                    session.imageTransform.rotateClockwise()
                }
            }

            pillButton("arrow.left.and.right.righttriangle.left.righttriangle.right", help: "Flip Horizontal") {
                withAnimation(.snappy(duration: 0.18)) {
                    session.imageTransform.toggleFlipHorizontal()
                }
            }

            if !session.imageTransform.isDefaultView {
                Divider().frame(height: 14).padding(.horizontal, 2)
                pillButton("arrow.counterclockwise", help: "Reset View") {
                    withAnimation(.snappy(duration: 0.18)) {
                        session.imageTransform.resetAll()
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.separator.opacity(0.4), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
    }

    private var zoomDisplayText: String {
        if session.imageTransform.isFitMode {
            return "Fit"
        }
        return "\(Int((session.imageTransform.scale * 100).rounded()))%"
    }

    private func pillButton(_ systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        #if os(macOS)
        .focusEffectDisabled()
        #endif
    }
}

// MARK: - macOS High-Performance Native Interactive Image Canvas

#if canImport(AppKit)
private struct MacInteractiveImageCanvas: NSViewRepresentable {
    let url: URL
    let metadata: ImageMetadata
    let isDark: Bool
    @Binding var transform: ImageTransformState

    func makeCoordinator() -> Coordinator {
        Coordinator(transform: $transform)
    }

    func makeNSView(context: Context) -> InteractiveImageHostView {
        let view = InteractiveImageHostView()
        view.onTransformChange = { next in
            context.coordinator.updateBinding(next)
        }
        view.setCanvasAppearance(isDark: isDark)
        view.load(url: url, metadata: metadata)
        view.applyTransform(transform)
        return view
    }

    func updateNSView(_ view: InteractiveImageHostView, context: Context) {
        context.coordinator.transform = $transform
        view.setCanvasAppearance(isDark: isDark)
        if view.currentURL != url {
            view.load(url: url, metadata: metadata)
        }
        view.applyTransform(transform)
    }

    @MainActor
    final class Coordinator {
        var transform: Binding<ImageTransformState>
        init(transform: Binding<ImageTransformState>) {
            self.transform = transform
        }
        func updateBinding(_ next: ImageTransformState) {
            if transform.wrappedValue != next {
                transform.wrappedValue = next
            }
        }
    }
}

/// Custom AppKit canvas delivering native trackpad pinch zoom, mouse-wheel zoom, click-and-drag pan
/// with grab hand cursor, double-click Fit ↔ 100% toggle, rotation/flip, animated GIFs, and checkerboard!
private final class InteractiveImageHostView: NSView {
    var onTransformChange: ((ImageTransformState) -> Void)?
    private(set) var currentURL: URL?

    private let checkerView = CheckerboardNSView()
    private let imageView = NSImageView()
    private let errorLabel = NSTextField(labelWithString: "Unable to decode image")
    private var loadedImage: NSImage?
    private var naturalPixelSize: NSSize = .zero
    private var transformState = ImageTransformState()
    private var isDragging = false
    private var isDarkCanvas = true
    private var dragStartPoint: NSPoint = .zero
    private var dragStartOffset: CGSize = .zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.masksToBounds = true

        checkerView.wantsLayer = true
        checkerView.isHidden = true
        addSubview(checkerView)

        imageView.wantsLayer = true
        imageView.imageScaling = .scaleAxesIndependently
        imageView.animates = true
        addSubview(imageView)

        errorLabel.alignment = .center
        errorLabel.font = .systemFont(ofSize: 13, weight: .medium)
        errorLabel.textColor = .secondaryLabelColor
        errorLabel.isHidden = true
        addSubview(errorLabel)

        let magnify = NSMagnificationGestureRecognizer(target: self, action: #selector(handleMagnify(_:)))
        addGestureRecognizer(magnify)
        updateStageBackground()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { false }

    func setCanvasAppearance(isDark: Bool) {
        isDarkCanvas = isDark
        checkerView.isDarkOverride = isDark
        updateStageBackground()
    }

    private func updateStageBackground() {
        let bg = isDarkCanvas
            ? NSColor(srgbRed: 0x14 / 255.0, green: 0x16 / 255.0, blue: 0x1A / 255.0, alpha: 1)
            : NSColor(srgbRed: 0xEC / 255.0, green: 0xEC / 255.0, blue: 0xED / 255.0, alpha: 1)
        layer?.backgroundColor = bg.cgColor
        checkerView.needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateStageBackground()
    }

    func load(url: URL, metadata: ImageMetadata) {
        currentURL = url
        let img = NSImage(contentsOf: url)
        loadedImage = img
        imageView.image = img
        imageView.animates = metadata.isAnimated

        if img == nil {
            naturalPixelSize = .zero
            checkerView.isHidden = true
            errorLabel.isHidden = false
            needsLayout = true
            return
        }
        errorLabel.isHidden = true

        if metadata.pixelWidth > 0 && metadata.pixelHeight > 0 {
            let backing = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            // 100% scale corresponds to 1 image pixel = 1 screen pixel on Retina or logical pt cleanly.
            naturalPixelSize = NSSize(
                width: CGFloat(metadata.pixelWidth) / backing,
                height: CGFloat(metadata.pixelHeight) / backing
            )
        } else if let img {
            naturalPixelSize = img.size
        } else {
            naturalPixelSize = .zero
        }
        checkerView.isHidden = !metadata.hasAlpha
        needsLayout = true
    }

    func applyTransform(_ next: ImageTransformState) {
        guard next != transformState else { return }
        transformState = next
        needsLayout = true
    }

    override func layout() {
        super.layout()
        if !errorLabel.isHidden {
            errorLabel.sizeToFit()
            errorLabel.frame = NSRect(
                x: (bounds.midX - errorLabel.frame.width / 2).rounded(),
                y: (bounds.midY - errorLabel.frame.height / 2).rounded(),
                width: errorLabel.frame.width,
                height: errorLabel.frame.height
            )
        }
        layoutImageAndChecker()
    }

    private func computeFitScale() -> CGFloat {
        guard naturalPixelSize.width > 0, naturalPixelSize.height > 0,
              bounds.width > 24, bounds.height > 24
        else { return 1.0 }

        let availW = bounds.width - 36
        let availH = bounds.height - 64
        let effW = transformState.isQuarterTurnRotated ? naturalPixelSize.height : naturalPixelSize.width
        let effH = transformState.isQuarterTurnRotated ? naturalPixelSize.width : naturalPixelSize.height
        let ratio = min(availW / max(effW, 1), availH / max(effH, 1))
        return min(ratio, 1.0) // Fit never upscales small crisp icons blurrily unless user zooms in!
    }

    private func effectiveScale() -> CGFloat {
        transformState.isFitMode ? computeFitScale() : transformState.scale
    }

    private func layoutImageAndChecker() {
        guard naturalPixelSize.width > 0, naturalPixelSize.height > 0 else {
            imageView.frame = .zero
            checkerView.frame = .zero
            return
        }

        let fit = computeFitScale()
        if abs(transformState.fitScale - fit) > 0.005 {
            transformState.fitScale = fit
            let updated = transformState
            DispatchQueue.main.async { [weak self] in
                self?.onTransformChange?(updated)
            }
        }

        let scale = transformState.isFitMode ? fit : transformState.scale
        let unrotatedW = (naturalPixelSize.width * scale).rounded()
        let unrotatedH = (naturalPixelSize.height * scale).rounded()

        let centerX = bounds.midX + transformState.offset.width
        let centerY = bounds.midY - transformState.offset.height

        let frameRect = NSRect(
            x: (centerX - unrotatedW / 2).rounded(),
            y: (centerY - unrotatedH / 2).rounded(),
            width: max(1, unrotatedW),
            height: max(1, unrotatedH)
        )

        // Reset layer transform before setting frame to avoid AppKit anchor-point shift.
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for target in [checkerView, imageView] {
            target.layer?.transform = CATransform3DIdentity
            target.frame = frameRect
            if let lyr = target.layer {
                let rad = -CGFloat(transformState.rotationDegrees) * .pi / 180.0
                var t = CATransform3DIdentity
                t = CATransform3DTranslate(t, frameRect.width / 2, frameRect.height / 2, 0)
                t = CATransform3DRotate(t, rad, 0, 0, 1)
                if transformState.flippedHorizontally {
                    t = CATransform3DScale(t, -1, 1, 1)
                }
                t = CATransform3DTranslate(t, -frameRect.width / 2, -frameRect.height / 2, 0)
                lyr.transform = t
            }
        }
        CATransaction.commit()
    }

    // MARK: - Native Mouse / Trackpad Gestures

    @objc private func handleMagnify(_ gesture: NSMagnificationGestureRecognizer) {
        guard naturalPixelSize.width > 0 else { return }
        if gesture.state == .began && transformState.isFitMode {
            transformState.scale = computeFitScale()
            transformState.isFitMode = false
        }
        let factor = 1.0 + gesture.magnification
        gesture.magnification = 0
        if factor > 0 {
            let nextScale = min(max(transformState.scale * factor, ImageTransformState.minScale), ImageTransformState.maxScale)
            transformState.isFitMode = false
            transformState.scale = nextScale
            needsLayout = true
            onTransformChange?(transformState)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard naturalPixelSize.width > 0 else {
            super.scrollWheel(with: event)
            return
        }
        // Discrete mouse wheel OR Command/Option + trackpad scroll zooms smoothly;
        // regular two-finger trackpad scroll pans the image!
        let isZoomGesture = !event.hasPreciseScrollingDeltas
            || event.modifierFlags.contains(.command)
            || event.modifierFlags.contains(.option)

        if isZoomGesture {
            let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.008 : event.scrollingDeltaY * 0.08
            guard abs(delta) > 0.0001 else { return }
            if transformState.isFitMode {
                transformState.scale = computeFitScale()
                transformState.isFitMode = false
            }
            let factor = exp(delta)
            let nextScale = min(max(transformState.scale * factor, ImageTransformState.minScale), ImageTransformState.maxScale)
            transformState.scale = nextScale
            needsLayout = true
            onTransformChange?(transformState)
        } else {
            // Trackpad two-finger pan
            transformState.offset.width += event.scrollingDeltaX
            transformState.offset.height += event.scrollingDeltaY
            needsLayout = true
            onTransformChange?(transformState)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            if transformState.isFitMode {
                let fit = computeFitScale()
                transformState.isFitMode = false
                transformState.scale = (fit >= 0.95) ? 2.0 : 1.0
                transformState.offset = .zero
            } else {
                transformState.fitToWindow()
            }
            needsLayout = true
            onTransformChange?(transformState)
            return
        }

        isDragging = true
        dragStartPoint = convert(event.locationInWindow, from: nil)
        dragStartOffset = transformState.offset
        NSCursor.closedHand.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let dx = pt.x - dragStartPoint.x
        let dy = pt.y - dragStartPoint.y
        transformState.offset = CGSize(
            width: dragStartOffset.width + dx,
            height: dragStartOffset.height - dy
        )
        needsLayout = true
        onTransformChange?(transformState)
    }

    override func mouseUp(with event: NSEvent) {
        if isDragging {
            isDragging = false
            NSCursor.pop()
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }
}

private final class CheckerboardNSView: NSView {
    var isDarkOverride: Bool?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let drawBounds = dirtyRect.intersection(bounds)
        guard !drawBounds.isEmpty else { return }
        let cell: CGFloat = 10
        let dark = isDarkOverride ?? (effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        let c1 = dark ? NSColor(white: 0.22, alpha: 1) : NSColor(white: 0.94, alpha: 1)
        let c2 = dark ? NSColor(white: 0.29, alpha: 1) : NSColor(white: 0.85, alpha: 1)

        c1.setFill()
        drawBounds.fill()

        c2.setFill()
        let startCol = Int(floor(drawBounds.minX / cell))
        let endCol = Int(ceil(drawBounds.maxX / cell))
        let startRow = Int(floor(drawBounds.minY / cell))
        let endRow = Int(ceil(drawBounds.maxY / cell))

        for row in startRow..<endRow {
            for col in startCol..<endCol where (row + col) % 2 == 0 {
                NSRect(x: CGFloat(col) * cell, y: CGFloat(row) * cell, width: cell, height: cell)
                    .intersection(bounds)
                    .fill()
            }
        }
    }
}

/// Crisp vector SVG viewer rendered via lazy `WKWebView` with transparent background & transform support.
private struct SVGPreviewCanvas: NSViewRepresentable {
    let url: URL
    @Binding var transform: ImageTransformState

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let wv = WKWebView(frame: .zero, configuration: config)
        wv.setValue(false, forKey: "drawsBackground")
        loadSVG(into: wv)
        return wv
    }

    func updateNSView(_ wv: WKWebView, context: Context) {
        if context.coordinator.lastURL != url {
            context.coordinator.lastURL = url
            loadSVG(into: wv)
        }
        let scale = transform.isFitMode ? 1.0 : Double(transform.scale)
        let rot = transform.rotationDegrees
        let flipX = transform.flippedHorizontally ? -1 : 1
        let tx = Double(transform.offset.width)
        let ty = Double(transform.offset.height)
        let js = """
        (function(){
          var el = document.getElementById('svg-wrap');
          if (el) {
            el.style.transform = 'translate(\(tx)px, \(ty)px) rotate(\(rot)deg) scale(\(scale * Double(flipX)), \(scale))';
          }
        })();
        """
        wv.evaluateJavaScript(js, completionHandler: nil)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var lastURL: URL?
    }

    private func loadSVG(into wv: WKWebView) {
        let svgRaw = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let html = """
        <!doctype html>
        <html><head><meta charset="utf-8"><style>
        html, body { margin:0; padding:0; width:100%; height:100%; overflow:hidden; background:transparent;
                     display:flex; align-items:center; justify-content:center;
                     user-select:none; -webkit-user-select:none; }
        #svg-wrap { max-width:90vw; max-height:85vh; display:flex; align-items:center; justify-content:center;
                    transition: transform 0.12s ease-out; }
        #svg-wrap svg { max-width:90vw; max-height:82vh; width:auto; height:auto; }
        </style></head><body><div id="svg-wrap">\(svgRaw)</div></body></html>
        """
        wv.loadHTMLString(html, baseURL: url.deletingLastPathComponent())
    }
}
#else
// MARK: - iOS Interactive Image Canvas

private struct IOSInteractiveImageCanvas: View {
    let url: URL
    let isSVG: Bool
    @Binding var transform: ImageTransformState

    @State private var uiImage: UIImage?
    @State private var pinchStartScale: CGFloat?
    @State private var dragStartOffset: CGSize?

    var body: some View {
        GeometryReader { _ in
            ZStack {
                if let uiImage {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(x: transform.flippedHorizontally ? -1 : 1, y: 1)
                        .rotationEffect(.degrees(transform.rotationDegrees))
                        .scaleEffect(transform.isFitMode ? 1.0 : transform.scale)
                        .offset(transform.offset)
                        .padding(16)
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                MagnifyGesture()
                    .onChanged { value in
                        let base = pinchStartScale ?? (transform.isFitMode ? 1.0 : transform.scale)
                        if pinchStartScale == nil { pinchStartScale = base }
                        transform.isFitMode = false
                        transform.scale = min(max(base * value.magnification, ImageTransformState.minScale), ImageTransformState.maxScale)
                    }
                    .onEnded { _ in pinchStartScale = nil }
            )
            .simultaneousGesture(
                DragGesture()
                    .onChanged { value in
                        let base = dragStartOffset ?? transform.offset
                        if dragStartOffset == nil { dragStartOffset = base }
                        transform.offset = CGSize(
                            width: base.width + value.translation.width,
                            height: base.height + value.translation.height
                        )
                    }
                    .onEnded { _ in dragStartOffset = nil }
            )
            .onTapGesture(count: 2) {
                withAnimation(.snappy(duration: 0.18)) {
                    if transform.isFitMode {
                        transform.setScale(2.0)
                    } else {
                        transform.fitToWindow()
                    }
                }
            }
        }
        .task(id: url) {
            uiImage = UIImage(contentsOfFile: url.path)
        }
    }
}
#endif

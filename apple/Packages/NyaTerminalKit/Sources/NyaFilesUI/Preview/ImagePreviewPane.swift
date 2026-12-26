import ImageIO
import NyaCore
import SwiftUI
import WebKit

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Sandboxed SVG Rendering Helpers (Zero-Click JS / Local File Escape Prevention)

/// Shared strict sandbox helpers for SVG preview:
/// - Caps raw SVG reads at 16 MiB on a background thread.
/// - Encodes SVG into `<img src="data:image/svg+xml;base64,...">`, which per WebKit/SVG spec
///   completely disables embedded `<script>`, event handlers, and external network fetches.
/// - Pairs with `.nonPersistent()`, `allowsContentJavaScript = false`, strict CSP, `baseURL: nil`,
///   and a delegate denying all navigations, while applying transforms via `WKContentWorld.defaultClient`.
public enum SandboxedSVGBuilder {
    public static let maxSVGBytes: Int64 = 16 * 1024 * 1024

    public static let cspHeader =
        "default-src 'none'; img-src data:; style-src 'unsafe-inline'; script-src 'none'; connect-src 'none'; frame-src 'none'; object-src 'none';"

    public nonisolated static func buildHTML(from url: URL, viewportViewportMeta: Bool = false) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
              fileSize >= 0,
              fileSize <= maxSVGBytes,
              let rawData = try? Data(contentsOf: url, options: .mappedIfSafe)
        else {
            return nil
        }
        return buildHTML(fromData: rawData, viewportViewportMeta: viewportViewportMeta)
    }

    public nonisolated static func buildHTML(fromData rawData: Data, viewportViewportMeta: Bool = false) -> String? {
        guard Int64(rawData.count) <= maxSVGBytes else { return nil }
        let base64 = rawData.base64EncodedString()
        let viewportTag = viewportViewportMeta
            ? #"<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=10.0, user-scalable=yes">"#
            : ""
        let maxW = viewportViewportMeta ? "92vw" : "90vw"
        let maxH = viewportViewportMeta ? "84vh" : "82vh"
        return """
        <!doctype html>
        <html><head><meta charset="utf-8">
        <meta name="referrer" content="no-referrer">
        <meta http-equiv="Content-Security-Policy" content="\(cspHeader)">
        \(viewportTag)
        <style>
        html, body { margin:0; padding:0; width:100%; height:100%; overflow:hidden; background:transparent;
                     display:flex; align-items:center; justify-content:center;
                     user-select:none; -webkit-user-select:none; }
        #svg-wrap { width:\(maxW); height:\(maxH); display:flex; align-items:center; justify-content:center;
                    transition: transform 0.12s ease-out; }
        #svg-wrap > img { width:100%; height:100%; max-width:\(maxW); max-height:\(maxH);
                          object-fit:contain; pointer-events:none; -webkit-user-drag:none; }
        </style></head><body><div id="svg-wrap"><img id="svg-img" alt="" src="data:image/svg+xml;base64,\(base64)"></div></body></html>
        """
    }

    @MainActor
    public static func makeSandboxedConfiguration() -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        return config
    }
}

/// Hardened `WKNavigationDelegate` + `WKUIDelegate` denying all navigations, popups, media capture,
/// and page JavaScript inside SVG preview `WKWebView`s.
@MainActor
final class SandboxedSVGNavigationDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        preferences.allowsContentJavaScript = false
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let urlStr = navigationAction.request.url?.absoluteString ?? ""
        if isMainFrame && navigationAction.navigationType == .other && urlStr == "about:blank" {
            decisionHandler(.allow, preferences)
        } else {
            decisionHandler(.cancel, preferences)
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        nil
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        decisionHandler(.deny)
    }
}

// MARK: - Shared Downsampled Static Image Decoder (EXIF-Oriented, OOM-Safe)

private enum SafeImageDecoder {
    #if os(iOS)
    static let maxStaticPixelSize: Int = 4096
    static let maxAnimatedFramePixelSize: Int = 2048
    #else
    static let maxStaticPixelSize: Int = 8192
    static let maxAnimatedFramePixelSize: Int = 4096
    #endif

    static func decodeDownsampledCGImage(at url: URL, maxPixelSize: Int = maxStaticPixelSize) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        if let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) {
            return thumb
        }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    static func frameDelay(source: CGImageSource, index: Int) -> TimeInterval {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            return 0.1
        }
        if let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
            if let d = gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double, d >= 0.02 { return d }
            if let d = gif[kCGImagePropertyGIFDelayTime] as? Double, d >= 0.02 { return d }
        }
        if let webp = props[kCGImagePropertyWebPDictionary] as? [CFString: Any] {
            if let d = webp[kCGImagePropertyWebPUnclampedDelayTime] as? Double, d >= 0.02 { return d }
            if let d = webp[kCGImagePropertyWebPDelayTime] as? Double, d >= 0.02 { return d }
        }
        if let png = props[kCGImagePropertyPNGDictionary] as? [CFString: Any] {
            if let d = png[kCGImagePropertyAPNGUnclampedDelayTime] as? Double, d >= 0.02 { return d }
            if let d = png[kCGImagePropertyAPNGDelayTime] as? Double, d >= 0.02 { return d }
        }
        return 0.1
    }
}

/// Full-featured built-in Image Preview pane:
/// - Smooth zoom (pinch, mouse wheel / ⌘-scroll, double-click Fit ↔ 100%, +/-/Fit/1:1 controls, 10%–1600%)
/// - Smooth ±90° rotation & horizontal flip
/// - Click-and-drag panning with native openHand / closedHand cursor
/// - Animated GIF / WebP playback (streaming dual-frame on iOS < 16 MiB) + sandboxed vector SVG rendering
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
            if content.isSVG {
                IOSSVGPreviewCanvas(
                    url: content.localURL,
                    transform: $session.imageTransform
                )
            } else {
                IOSInteractiveImageCanvas(
                    url: content.localURL,
                    metadata: content.metadata,
                    isDark: colorScheme == .dark,
                    transform: $session.imageTransform,
                    onSwipePrevious: session.canGoPrevious ? { session.goPrevious() } : nil,
                    onSwipeNext: session.canGoNext ? { session.goNext() } : nil
                )
            }
            #endif

            #if os(macOS)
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

            VStack {
                Spacer()
                imageControlPill
                    .padding(.bottom, 14)
            }
            #endif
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
/// with grab hand cursor, double-click Fit ↔ 100% toggle, rotation/flip, background EXIF-oriented
/// downsampled decoding, animated GIFs, and transparency checkerboard.
private final class InteractiveImageHostView: NSView {
    var onTransformChange: ((ImageTransformState) -> Void)?
    private(set) var currentURL: URL?

    private let checkerView = CheckerboardNSView()
    private let imageView = NSImageView()
    private let errorLabel = NSTextField(labelWithString: "Unable to decode image")
    private var loadedImage: NSImage?
    private var decodeTask: Task<Void, Never>?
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

    deinit {
        decodeTask?.cancel()
    }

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
        decodeTask?.cancel()
        currentURL = url
        loadedImage = nil
        imageView.image = nil
        checkerView.isHidden = true
        errorLabel.isHidden = true
        naturalPixelSize = .zero

        let isAnimated = metadata.isAnimated
        let hasAlpha = metadata.hasAlpha
        let metaW = metadata.pixelWidth
        let metaH = metadata.pixelHeight

        decodeTask = Task { [weak self] in
            let decodedCG: CGImage?
            let animatedData: Data?
            if isAnimated {
                // Keep native GIF/WebP animation on macOS by reading bytes off main thread.
                let data = await Task.detached(priority: .userInitiated) {
                    try? Data(contentsOf: url, options: .mappedIfSafe)
                }.value
                animatedData = data
                decodedCG = nil
            } else {
                animatedData = nil
                decodedCG = await Task.detached(priority: .userInitiated) {
                    SafeImageDecoder.decodeDownsampledCGImage(at: url)
                }.value
            }

            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.currentURL == url else { return }
                let img: NSImage?
                if let animatedData {
                    img = NSImage(data: animatedData)
                } else if let decodedCG {
                    img = NSImage(cgImage: decodedCG, size: NSSize(width: decodedCG.width, height: decodedCG.height))
                } else {
                    img = NSImage(contentsOf: url)
                }

                self.loadedImage = img
                self.imageView.image = img
                self.imageView.animates = isAnimated

                guard let img else {
                    self.naturalPixelSize = .zero
                    self.checkerView.isHidden = true
                    self.errorLabel.isHidden = false
                    self.needsLayout = true
                    return
                }
                self.errorLabel.isHidden = true

                let backing = self.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
                if let decodedCG, decodedCG.width > 0 && decodedCG.height > 0 {
                    // Use oriented pixel dimensions from EXIF-transformed CGImage (never stretched!).
                    let effW = metaW > 0 ? metaW : decodedCG.width
                    let effH = metaH > 0 ? metaH : decodedCG.height
                    self.naturalPixelSize = NSSize(
                        width: CGFloat(effW) / backing,
                        height: CGFloat(effH) / backing
                    )
                } else if metaW > 0 && metaH > 0 {
                    self.naturalPixelSize = NSSize(
                        width: CGFloat(metaW) / backing,
                        height: CGFloat(metaH) / backing
                    )
                } else {
                    self.naturalPixelSize = img.size
                }
                self.checkerView.isHidden = !hasAlpha
                self.needsLayout = true
            }
        }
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
        return min(ratio, 1.0)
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

/// Interactive subclass forwarding scroll-wheel & pinch gestures on macOS SVG preview into `$transform`.
private final class SandboxedMacSVGWebView: WKWebView {
    var onZoomFactor: ((CGFloat) -> Void)?
    var onPanDelta: ((CGFloat, CGFloat) -> Void)?

    override func scrollWheel(with event: NSEvent) {
        let isZoomGesture = !event.hasPreciseScrollingDeltas
            || event.modifierFlags.contains(.command)
            || event.modifierFlags.contains(.option)
        if isZoomGesture {
            let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.008 : event.scrollingDeltaY * 0.08
            guard abs(delta) > 0.0001 else { return }
            onZoomFactor?(exp(delta))
        } else {
            onPanDelta?(event.scrollingDeltaX, event.scrollingDeltaY)
        }
    }

    override func magnify(with event: NSEvent) {
        let factor = 1.0 + event.magnification
        if factor > 0 {
            onZoomFactor?(factor)
        }
    }
}

/// Crisp, fully sandboxed vector SVG viewer for macOS:
/// - Background load capped at 16 MiB -> `<img src="data:image/svg+xml;base64,...">`
/// - `.nonPersistent()` data store, `allowsContentJavaScript = false`, strict CSP, `baseURL: nil`,
///   and navigation-blocking delegate
/// - Transform applied strictly inside `WKContentWorld.defaultClient`
private struct SVGPreviewCanvas: NSViewRepresentable {
    let url: URL
    @Binding var transform: ImageTransformState

    func makeCoordinator() -> Coordinator {
        Coordinator(transform: $transform)
    }

    func makeNSView(context: Context) -> SandboxedMacSVGWebView {
        let config = SandboxedSVGBuilder.makeSandboxedConfiguration()
        let wv = SandboxedMacSVGWebView(frame: .zero, configuration: config)
        wv.setValue(false, forKey: "drawsBackground")
        wv.navigationDelegate = context.coordinator.navDelegate
        wv.uiDelegate = context.coordinator.navDelegate
        wv.onZoomFactor = { [weak coord = context.coordinator] factor in
            coord?.applyZoomFactor(factor)
        }
        wv.onPanDelta = { [weak coord = context.coordinator] dx, dy in
            coord?.applyPanDelta(dx: dx, dy: dy)
        }
        context.coordinator.lastURL = url
        context.coordinator.loadSVG(url: url, into: wv)
        return wv
    }

    func updateNSView(_ wv: SandboxedMacSVGWebView, context: Context) {
        context.coordinator.transform = $transform
        if context.coordinator.lastURL != url {
            context.coordinator.lastURL = url
            context.coordinator.loadSVG(url: url, into: wv)
        }
        context.coordinator.applyTransform(transform, to: wv)
    }

    @MainActor
    final class Coordinator {
        var transform: Binding<ImageTransformState>
        var lastURL: URL?
        let navDelegate = SandboxedSVGNavigationDelegate()
        private var loadTask: Task<Void, Never>?

        init(transform: Binding<ImageTransformState>) {
            self.transform = transform
        }

        deinit {
            loadTask?.cancel()
        }

        func loadSVG(url: URL, into wv: WKWebView) {
            loadTask?.cancel()
            loadTask = Task { [weak self, weak wv] in
                let html = await Task.detached(priority: .userInitiated) {
                    SandboxedSVGBuilder.buildHTML(from: url, viewportViewportMeta: false)
                }.value
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self, weak wv] in
                    guard let self, let wv, self.lastURL == url else { return }
                    if let html {
                        wv.loadHTMLString(html, baseURL: nil)
                    } else {
                        wv.loadHTMLString(
                            "<!doctype html><html><body style='margin:0;display:flex;align-items:center;justify-content:center;height:100vh;color:#888;font:13px -apple-system,sans-serif;'>SVG exceeds 16 MB preview limit</body></html>",
                            baseURL: nil
                        )
                    }
                }
            }
        }

        func applyTransform(_ t: ImageTransformState, to wv: WKWebView) {
            let scale = t.isFitMode ? 1.0 : Double(t.scale)
            let rot = t.rotationDegrees
            let flipX = t.flippedHorizontally ? -1 : 1
            let tx = Double(t.offset.width)
            let ty = Double(t.offset.height)
            let js = """
            (function(){
              var el = document.getElementById('svg-wrap');
              if (el) {
                el.style.transform = 'translate(\(tx)px, \(ty)px) rotate(\(rot)deg) scale(\(scale * Double(flipX)), \(scale))';
              }
            })();
            """
            wv.evaluateJavaScript(js, in: nil, in: .defaultClient, completionHandler: nil)
        }

        func applyZoomFactor(_ factor: CGFloat) {
            var next = transform.wrappedValue
            next.zoom(by: factor)
            transform.wrappedValue = next
        }

        func applyPanDelta(dx: CGFloat, dy: CGFloat) {
            var next = transform.wrappedValue
            next.offset.width += dx
            next.offset.height += dy
            transform.wrappedValue = next
        }
    }
}
#else
// MARK: - iOS Dual-Frame Streaming Animated Image Player (< 16 MiB RAM!)

@MainActor
private final class IOSAnimatedImagePlayer {
    private let source: CGImageSource
    private let frameCount: Int
    private let delays: [TimeInterval]
    private let decodeQueue = DispatchQueue(label: "moe.lyn.nyaterminal.v2.animdecode", qos: .userInitiated)
    private final class DisplayLinkProxy: NSObject {
        weak var owner: IOSAnimatedImagePlayer?
        init(_ owner: IOSAnimatedImagePlayer) { self.owner = owner }
        @MainActor @objc func tick(_ link: CADisplayLink) {
            owner?.step(link)
        }
    }

    private weak var targetImageView: UIImageView?

    private var displayLink: CADisplayLink?
    private var currentFrameIndex: Int = 0
    private var accumulatedTime: TimeInterval = 0
    private var lastTimestamp: CFTimeInterval = 0
    private var nextDecodedIndex: Int = -1
    private var nextDecodedImage: UIImage?
    private var isDecodingNext: Bool = false
    private var stopped: Bool = false

    init?(url: URL, targetImageView: UIImageView) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let count = CGImageSourceGetCount(src)
        guard count > 1 else { return nil }
        self.source = src
        self.frameCount = count
        self.delays = (0..<count).map { SafeImageDecoder.frameDelay(source: src, index: $0) }
        self.targetImageView = targetImageView
    }

    func start(initialFrame: UIImage, attachDisplayLink: Bool) {
        stop()
        stopped = false
        currentFrameIndex = 0
        accumulatedTime = 0
        lastTimestamp = 0
        targetImageView?.image = initialFrame
        if attachDisplayLink {
            attachLinkIfNeeded()
        }
    }

    func setAttachedToWindow(_ attached: Bool) {
        guard !stopped else { return }
        if attached {
            attachLinkIfNeeded()
        } else {
            displayLink?.invalidate()
            displayLink = nil
            lastTimestamp = 0
        }
    }

    private func attachLinkIfNeeded() {
        guard !stopped, displayLink == nil else { return }
        lastTimestamp = 0
        prefetchFrame(index: (currentFrameIndex + 1) % frameCount)
        let proxy = DisplayLinkProxy(self)
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func stop() {
        stopped = true
        displayLink?.invalidate()
        displayLink = nil
        nextDecodedImage = nil
        nextDecodedIndex = -1
        isDecodingNext = false
    }

    deinit {
        displayLink?.invalidate()
    }

    fileprivate func step(_ link: CADisplayLink) {
        guard !stopped, let imageView = targetImageView else {
            stop()
            return
        }
        if lastTimestamp == 0 {
            lastTimestamp = link.timestamp
            return
        }
        let dt = min(link.timestamp - lastTimestamp, 0.25)
        lastTimestamp = link.timestamp
        accumulatedTime += dt

        let currentDelay = delays[currentFrameIndex]
        guard accumulatedTime >= currentDelay else { return }

        let nextIdx = (currentFrameIndex + 1) % frameCount
        if nextDecodedIndex == nextIdx, let ready = nextDecodedImage {
            accumulatedTime = 0
            currentFrameIndex = nextIdx
            imageView.image = ready
            nextDecodedImage = nil
            nextDecodedIndex = -1
            prefetchFrame(index: (nextIdx + 1) % frameCount)
        } else if !isDecodingNext {
            prefetchFrame(index: nextIdx)
        }
    }

    private func prefetchFrame(index: Int) {
        guard !stopped, !isDecodingNext else { return }
        isDecodingNext = true
        let src = source
        decodeQueue.async { [weak self] in
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: SafeImageDecoder.maxAnimatedFramePixelSize,
            ]
            let cg = CGImageSourceCreateThumbnailAtIndex(src, index, opts as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(src, index, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            let img = cg.map { UIImage(cgImage: $0) }
            Task { @MainActor [weak self] in
                guard let self, !self.stopped else { return }
                self.isDecodingNext = false
                if let img {
                    self.nextDecodedIndex = index
                    self.nextDecodedImage = img
                }
            }
        }
    }
}

// MARK: - iOS Native Photos-Grade Interactive Image Canvas

private struct IOSInteractiveImageCanvas: UIViewRepresentable {
    let url: URL
    let metadata: ImageMetadata
    let isDark: Bool
    @Binding var transform: ImageTransformState
    let onSwipePrevious: (() -> Void)?
    let onSwipeNext: (() -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(transform: $transform)
    }

    func makeUIView(context: Context) -> IOSZoomableImageHostView {
        let view = IOSZoomableImageHostView()
        view.onTransformChange = { next in
            context.coordinator.updateBinding(next)
        }
        view.onSwipePrevious = onSwipePrevious
        view.onSwipeNext = onSwipeNext
        view.setCanvasAppearance(isDark: isDark)
        view.load(url: url, metadata: metadata)
        view.applyTransform(transform, animated: false)
        return view
    }

    func updateUIView(_ view: IOSZoomableImageHostView, context: Context) {
        context.coordinator.transform = $transform
        view.onSwipePrevious = onSwipePrevious
        view.onSwipeNext = onSwipeNext
        view.setCanvasAppearance(isDark: isDark)
        if view.currentURL != url {
            view.load(url: url, metadata: metadata)
        }
        view.applyTransform(transform, animated: true)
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

@MainActor
private final class IOSZoomableImageHostView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    var onTransformChange: ((ImageTransformState) -> Void)?
    var onSwipePrevious: (() -> Void)?
    var onSwipeNext: (() -> Void)?
    private(set) var currentURL: URL?

    private let scrollView = UIScrollView()
    private let zoomContainer = UIView()
    private let checkerView = CheckerboardUIView()
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let errorLabel = UILabel()

    private var decodeTask: Task<Void, Never>?
    private var animatedPlayer: IOSAnimatedImagePlayer?
    private var naturalPointSize: CGSize = .zero
    private var baseFittedSize: CGSize = .zero
    private var fitScale: CGFloat = 1.0
    private var transformState = ImageTransformState()
    private var isSyncingFromScroll = false
    private var lastBoundsSize: CGSize = .zero

    private lazy var swipeLeftGesture: UISwipeGestureRecognizer = {
        let g = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipeLeft))
        g.direction = .left
        g.delegate = self
        return g
    }()

    private lazy var swipeRightGesture: UISwipeGestureRecognizer = {
        let g = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipeRight))
        g.direction = .right
        g.delegate = self
        return g
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true

        scrollView.delegate = self
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 10.0
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.decelerationRate = .fast
        addSubview(scrollView)

        zoomContainer.backgroundColor = .clear
        scrollView.addSubview(zoomContainer)

        checkerView.isHidden = true
        zoomContainer.addSubview(checkerView)

        imageView.contentMode = .scaleToFill
        imageView.clipsToBounds = true
        zoomContainer.addSubview(imageView)

        spinner.hidesWhenStopped = true
        addSubview(spinner)

        errorLabel.text = "Unable to decode image"
        errorLabel.font = .systemFont(ofSize: 14, weight: .medium)
        errorLabel.textColor = .secondaryLabel
        errorLabel.textAlignment = .center
        errorLabel.isHidden = true
        addSubview(errorLabel)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
        scrollView.addGestureRecognizer(swipeLeftGesture)
        scrollView.addGestureRecognizer(swipeRightGesture)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        decodeTask?.cancel()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        animatedPlayer?.setAttachedToWindow(window != nil)
    }

    func setCanvasAppearance(isDark: Bool) {
        let bg = isDark
            ? UIColor(red: 0x14 / 255.0, green: 0x16 / 255.0, blue: 0x1A / 255.0, alpha: 1)
            : UIColor(red: 0xEC / 255.0, green: 0xEC / 255.0, blue: 0xED / 255.0, alpha: 1)
        backgroundColor = bg
        scrollView.backgroundColor = bg
        checkerView.isDark = isDark
    }

    func load(url: URL, metadata: ImageMetadata) {
        decodeTask?.cancel()
        animatedPlayer?.stop()
        animatedPlayer = nil
        currentURL = url
        imageView.image = nil
        checkerView.isHidden = true
        errorLabel.isHidden = true
        naturalPointSize = .zero
        baseFittedSize = .zero
        scrollView.zoomScale = 1.0
        spinner.startAnimating()

        let screenScale = max(traitCollection.displayScale, 2.0)
        let isAnimated = metadata.isAnimated
        let hasAlpha = metadata.hasAlpha
        let metaW = metadata.pixelWidth
        let metaH = metadata.pixelHeight

        decodeTask = Task { [weak self] in
            let maxPx = isAnimated ? SafeImageDecoder.maxAnimatedFramePixelSize : SafeImageDecoder.maxStaticPixelSize
            let firstCG = await Task.detached(priority: .userInitiated) {
                SafeImageDecoder.decodeDownsampledCGImage(at: url, maxPixelSize: maxPx)
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.currentURL == url else { return }
                self.spinner.stopAnimating()
                guard let firstCG else {
                    self.errorLabel.isHidden = false
                    return
                }
                let firstImg = UIImage(cgImage: firstCG)
                self.errorLabel.isHidden = true
                self.checkerView.isHidden = !hasAlpha

                if isAnimated, let player = IOSAnimatedImagePlayer(url: url, targetImageView: self.imageView) {
                    self.animatedPlayer = player
                    player.start(initialFrame: firstImg, attachDisplayLink: self.window != nil)
                } else {
                    self.imageView.image = firstImg
                }

                if metaW > 0 && metaH > 0 {
                    self.naturalPointSize = CGSize(
                        width: CGFloat(metaW) / screenScale,
                        height: CGFloat(metaH) / screenScale
                    )
                } else {
                    self.naturalPointSize = CGSize(
                        width: CGFloat(firstCG.width) / screenScale,
                        height: CGFloat(firstCG.height) / screenScale
                    )
                }
                self.relayoutBaseCanvas(resetZoom: true)
            }
        }
    }

    func applyTransform(_ next: ImageTransformState, animated: Bool) {
        let rotOrFlipChanged = next.rotationSteps != transformState.rotationSteps
            || next.flippedHorizontally != transformState.flippedHorizontally
        let scaleOrFitChanged = next.isFitMode != transformState.isFitMode
            || abs(next.scale - transformState.scale) > 0.005

        transformState = next

        if rotOrFlipChanged {
            let applyRot = {
                self.relayoutBaseCanvas(resetZoom: true)
            }
            if animated {
                UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseInOut], animations: applyRot)
            } else {
                applyRot()
            }
            return
        }

        if scaleOrFitChanged && !isSyncingFromScroll && baseFittedSize.width > 0 {
            let targetZoom: CGFloat
            if next.isFitMode {
                targetZoom = 1.0
            } else {
                let desired = next.scale / max(fitScale, 0.01)
                targetZoom = min(max(desired, scrollView.minimumZoomScale), scrollView.maximumZoomScale)
            }
            if abs(scrollView.zoomScale - targetZoom) > 0.01 {
                scrollView.setZoomScale(targetZoom, animated: animated)
                centerContent()
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scrollView.frame = bounds
        spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)
        errorLabel.frame = CGRect(x: 20, y: bounds.midY - 16, width: max(0, bounds.width - 40), height: 32)
        if bounds.size != lastBoundsSize {
            lastBoundsSize = bounds.size
            relayoutBaseCanvas(resetZoom: scrollView.zoomScale <= 1.02)
        }
    }

    private func relayoutBaseCanvas(resetZoom: Bool) {
        guard naturalPointSize.width > 0, naturalPointSize.height > 0,
              bounds.width > 20, bounds.height > 20
        else { return }

        let prevZoom = resetZoom ? 1.0 : scrollView.zoomScale
        scrollView.zoomScale = 1.0

        let availW = bounds.width - 16
        let availH = bounds.height - 16
        let rotated = transformState.isQuarterTurnRotated
        let effNaturalW = rotated ? naturalPointSize.height : naturalPointSize.width
        let effNaturalH = rotated ? naturalPointSize.width : naturalPointSize.height

        let ratio = min(availW / max(effNaturalW, 1), availH / max(effNaturalH, 1))
        let computedFit = (max(effNaturalW, effNaturalH) >= 120) ? ratio : min(ratio, 2.0)
        fitScale = computedFit

        if abs(transformState.fitScale - computedFit) > 0.005 {
            transformState.fitScale = computedFit
            let updated = transformState
            DispatchQueue.main.async { [weak self] in
                self?.onTransformChange?(updated)
            }
        }

        let fittedBoxW = (effNaturalW * computedFit).rounded()
        let fittedBoxH = (effNaturalH * computedFit).rounded()
        baseFittedSize = CGSize(width: max(1, fittedBoxW), height: max(1, fittedBoxH))

        zoomContainer.transform = .identity
        zoomContainer.frame = CGRect(origin: .zero, size: baseFittedSize)
        scrollView.contentSize = baseFittedSize

        let unrotatedW = (naturalPointSize.width * computedFit).rounded()
        let unrotatedH = (naturalPointSize.height * computedFit).rounded()
        let innerRect = CGRect(
            x: (baseFittedSize.width - unrotatedW) / 2,
            y: (baseFittedSize.height - unrotatedH) / 2,
            width: max(1, unrotatedW),
            height: max(1, unrotatedH)
        )

        let rad = CGFloat(transformState.rotationDegrees) * .pi / 180.0
        var t = CGAffineTransform.identity
        t = t.rotated(by: rad)
        if transformState.flippedHorizontally {
            t = t.scaledBy(x: -1, y: 1)
        }

        for target in [checkerView, imageView] {
            target.transform = .identity
            target.frame = innerRect
            target.transform = t
        }
        checkerView.setNeedsDisplay()

        let maxActualZoom = (1.0 / max(computedFit, 0.05)) * 2.5
        scrollView.maximumZoomScale = min(max(6.0, maxActualZoom), 16.0)
        scrollView.zoomScale = min(max(prevZoom, 1.0), scrollView.maximumZoomScale)
        centerContent()
    }

    private func centerContent() {
        let contentW = scrollView.contentSize.width
        let contentH = scrollView.contentSize.height
        let insetX = max(0, (scrollView.bounds.width - contentW) / 2)
        let insetY = max(0, (scrollView.bounds.height - contentH) / 2)
        scrollView.contentInset = UIEdgeInsets(top: insetY, left: insetX, bottom: insetY, right: insetX)
    }

    // MARK: - UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        baseFittedSize.width > 0 ? zoomContainer : nil
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContent()
        reportZoomState()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        centerContent()
        reportZoomState()
    }

    private func reportZoomState() {
        isSyncingFromScroll = true
        defer { isSyncingFromScroll = false }
        let z = scrollView.zoomScale
        if z <= 1.02 {
            transformState.isFitMode = true
            transformState.scale = 1.0
        } else {
            transformState.isFitMode = false
            transformState.scale = min(max(z * fitScale, ImageTransformState.minScale), ImageTransformState.maxScale)
        }
        onTransformChange?(transformState)
    }

    // MARK: - Gestures

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard baseFittedSize.width > 0 else { return }
        if scrollView.zoomScale > 1.05 {
            scrollView.setZoomScale(1.0, animated: true)
        } else {
            let targetScale = min(max(2.5, 1.0 / max(fitScale, 0.25)), scrollView.maximumZoomScale)
            let pointInView = gesture.location(in: zoomContainer)
            let zoomW = scrollView.bounds.width / targetScale
            let zoomH = scrollView.bounds.height / targetScale
            let zoomRect = CGRect(
                x: pointInView.x - zoomW / 2,
                y: pointInView.y - zoomH / 2,
                width: zoomW,
                height: zoomH
            )
            scrollView.zoom(to: zoomRect, animated: true)
        }
    }

    @objc private func handleSwipeLeft() {
        guard scrollView.zoomScale <= 1.02, let onSwipeNext else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onSwipeNext()
    }

    @objc private func handleSwipeRight() {
        guard scrollView.zoomScale <= 1.02, let onSwipePrevious else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onSwipePrevious()
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === swipeLeftGesture {
            return scrollView.zoomScale <= 1.02 && onSwipeNext != nil
        }
        if gestureRecognizer === swipeRightGesture {
            return scrollView.zoomScale <= 1.02 && onSwipePrevious != nil
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        if gestureRecognizer === swipeLeftGesture || gestureRecognizer === swipeRightGesture {
            return otherGestureRecognizer === scrollView.panGestureRecognizer
        }
        return false
    }
}

private final class CheckerboardUIView: UIView {
    var isDark: Bool = true {
        didSet { if isDark != oldValue { setNeedsDisplay() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentMode = .redraw
        isOpaque = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ rect: CGRect) {
        let cell: CGFloat = 10
        let c1 = isDark ? UIColor(white: 0.22, alpha: 1) : UIColor(white: 0.94, alpha: 1)
        let c2 = isDark ? UIColor(white: 0.29, alpha: 1) : UIColor(white: 0.85, alpha: 1)

        c1.setFill()
        UIRectFill(rect)

        c2.setFill()
        let startCol = Int(floor(rect.minX / cell))
        let endCol = Int(ceil(rect.maxX / cell))
        let startRow = Int(floor(rect.minY / cell))
        let endRow = Int(ceil(rect.maxY / cell))

        for row in startRow..<endRow {
            for col in startCol..<endCol where (row + col) % 2 == 0 {
                let tile = CGRect(x: CGFloat(col) * cell, y: CGFloat(row) * cell, width: cell, height: cell)
                    .intersection(bounds)
                UIRectFill(tile)
            }
        }
    }
}

/// Crisp, fully sandboxed vector SVG viewer for iOS with synchronized zoom binding, rotation, and flip.
private struct IOSSVGPreviewCanvas: UIViewRepresentable {
    let url: URL
    @Binding var transform: ImageTransformState

    func makeCoordinator() -> Coordinator {
        Coordinator(transform: $transform)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = SandboxedSVGBuilder.makeSandboxedConfiguration()
        let wv = WKWebView(frame: .zero, configuration: config)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.backgroundColor = .clear
        wv.scrollView.minimumZoomScale = 1.0
        wv.scrollView.maximumZoomScale = 10.0
        // Do NOT replace `wv.scrollView.delegate` — WebKit relies on its internal delegate to
        // return `WKContentView` from `viewForZooming(in:)` for pinch-to-zoom and `setZoomScale`.
        wv.navigationDelegate = context.coordinator.navDelegate
        wv.uiDelegate = context.coordinator.navDelegate
        context.coordinator.observeZoom(of: wv)
        context.coordinator.lastURL = url
        context.coordinator.loadSVG(url: url, into: wv)
        return wv
    }

    func updateUIView(_ wv: WKWebView, context: Context) {
        context.coordinator.transform = $transform
        if context.coordinator.lastURL != url {
            context.coordinator.lastURL = url
            context.coordinator.loadSVG(url: url, into: wv)
        }
        context.coordinator.syncTransform(transform, to: wv)
    }

    @MainActor
    final class Coordinator: NSObject {
        var transform: Binding<ImageTransformState>
        var lastURL: URL?
        let navDelegate = SandboxedSVGNavigationDelegate()
        private var loadTask: Task<Void, Never>?
        private var zoomObservation: NSKeyValueObservation?
        private var isSyncingFromScroll = false

        init(transform: Binding<ImageTransformState>) {
            self.transform = transform
        }

        deinit {
            loadTask?.cancel()
            zoomObservation?.invalidate()
        }

        func observeZoom(of wv: WKWebView) {
            zoomObservation?.invalidate()
            zoomObservation = wv.scrollView.observe(\.zoomScale, options: [.new]) { [weak self] scrollView, _ in
                let scale = scrollView.zoomScale
                Task { @MainActor [weak self] in
                    self?.handleZoomScaleChange(scale)
                }
            }
        }

        private func handleZoomScaleChange(_ zoomScale: CGFloat) {
            isSyncingFromScroll = true
            defer { isSyncingFromScroll = false }
            var next = transform.wrappedValue
            if zoomScale <= 1.02 {
                next.isFitMode = true
                next.scale = 1.0
            } else {
                next.isFitMode = false
                next.scale = min(max(zoomScale, ImageTransformState.minScale), ImageTransformState.maxScale)
            }
            if transform.wrappedValue != next {
                transform.wrappedValue = next
            }
        }

        func loadSVG(url: URL, into wv: WKWebView) {
            loadTask?.cancel()
            loadTask = Task { [weak self, weak wv] in
                let html = await Task.detached(priority: .userInitiated) {
                    SandboxedSVGBuilder.buildHTML(from: url, viewportViewportMeta: true)
                }.value
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self, weak wv] in
                    guard let self, let wv, self.lastURL == url else { return }
                    if let html {
                        wv.loadHTMLString(html, baseURL: nil)
                    } else {
                        wv.loadHTMLString(
                            "<!doctype html><html><body style='margin:0;display:flex;align-items:center;justify-content:center;height:100vh;color:#888;font:14px -apple-system,sans-serif;'>SVG exceeds 16 MB preview limit</body></html>",
                            baseURL: nil
                        )
                    }
                }
            }
        }

        func syncTransform(_ t: ImageTransformState, to wv: WKWebView) {
            if !isSyncingFromScroll {
                let desiredZoom = t.isFitMode ? 1.0 : min(max(t.scale, wv.scrollView.minimumZoomScale), wv.scrollView.maximumZoomScale)
                if abs(wv.scrollView.zoomScale - desiredZoom) > 0.02 {
                    wv.scrollView.setZoomScale(desiredZoom, animated: true)
                }
            }
            let rot = t.rotationDegrees
            let flipX = t.flippedHorizontally ? -1 : 1
            let js = """
            (function(){
              var el = document.getElementById('svg-wrap');
              if (el) {
                el.style.transform = 'rotate(\(rot)deg) scale(\(flipX), 1)';
              }
            })();
            """
            wv.evaluateJavaScript(js, in: nil, in: .defaultClient, completionHandler: nil)
        }
    }
}
#endif

import Foundation
import NyaCore
import Observation
import SwiftUI
import WebKit

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

public enum PreviewWebMode: Equatable, Sendable {
    case idle
    case markdown
    case html
}

/// Shared cross-platform WebKit controller powering BOTH `MarkdownPreviewPane` (offline GFM +
/// multimedia + KaTeX + lazy Mermaid) and `HTMLPreviewPane` (directory-sandboxed remote HTML).
///
/// Security & lifecycle invariants:
/// - Non-persistent `WKWebsiteDataStore` so preview sessions never leak cookies or storage.
/// - Host focus/selection observer runs strictly in `WKContentWorld.defaultClient` (invisible to
///   page JS, and still active even when HTML JavaScript is disabled).
/// - Page bridge (`nyaPreview`) only accepts messages when `mode == .markdown` from the main frame
///   of `nya-app://`, preventing untrusted HTML pages or embedded iframes from accessing host actions.
/// - Scoped `backForwardList` checks prevent navigating back into stale tokens or prior files.
@MainActor
@Observable
public final class PreviewWebController: NSObject {
    public private(set) var mode: PreviewWebMode = .idle
    public private(set) var isLoading: Bool = false
    public private(set) var estimatedProgress: Double = 0
    public private(set) var canGoBack: Bool = false
    public private(set) var canGoForward: Bool = false
    public private(set) var pageZoom: Double = 1.0
    public private(set) var isLightboxOpen: Bool = false
    public private(set) var isTextInputFocused: Bool = false
    public private(set) var isMediaControlFocused: Bool = false
    public private(set) var hasTextSelection: Bool = false
    /// Disabled by default for defense-in-depth when previewing untrusted remote HTML; users can
    /// opt in per session via the toolbar toggle or HTML security banner.
    public var htmlJavaScriptEnabled: Bool = false

    // macOS web find bar state
    public var isFindBarVisible: Bool = false
    public var findQuery: String = ""
    public private(set) var findNotFound: Bool = false
    public private(set) var findFocusToken: UInt64 = 0

    @ObservationIgnored public let appAssetHandler: PreviewAppAssetSchemeHandler
    @ObservationIgnored public let fileSchemeHandler: RemoteFileSchemeHandler
    @ObservationIgnored public let webView: WKWebView

    @ObservationIgnored public var onOpenExternalURL: ((URL) -> Void)?
    @ObservationIgnored public var onOpenRemoteFile: ((String, String) -> Void)? // (nodeId, remotePath)
    @ObservationIgnored public var onCopyText: ((String, String) -> Void)?        // (text, toast)
    @ObservationIgnored public var onCopyRemoteImage: ((String, String) -> Void)? // (nodeId, remotePath)
    @ObservationIgnored public var onShowToast: ((String) -> Void)?

    @ObservationIgnored private var currentNodeId: String = ""
    @ObservationIgnored private var currentDocumentDirectory: String = "/"
    @ObservationIgnored private var activeScopeToken: String?
    @ObservationIgnored private var grantedURLToRemotePath: [String: String] = [:]
    @ObservationIgnored private var isMarkdownShellReady: Bool = false
    @ObservationIgnored private var isLoadingMarkdownShell: Bool = false
    @ObservationIgnored private weak var activeShellNavigation: WKNavigation?
    @ObservationIgnored private var pendingMarkdownPayload: [String: Any]?
    @ObservationIgnored private var lastMarkdownPayload: [String: Any]?
    @ObservationIgnored private var lastMarkdownRenderKey: MarkdownRenderKey?
    @ObservationIgnored private var lastHTMLRenderKey: HTMLRenderKey?
    @ObservationIgnored private var markdownExtractTask: Task<Void, Never>?
    @ObservationIgnored private var markdownRenderGeneration: UInt64 = 0

    @ObservationIgnored private var progressObservation: NSKeyValueObservation?
    @ObservationIgnored private var loadingObservation: NSKeyValueObservation?
    @ObservationIgnored private var backObservation: NSKeyValueObservation?
    @ObservationIgnored private var forwardObservation: NSKeyValueObservation?

    private struct MarkdownRenderKey: Equatable {
        let nodeId: String
        let path: String
        let textHash: Int
        let textLength: Int
    }

    private struct HTMLRenderKey: Equatable {
        let nodeId: String
        let path: String
        let modifiedUnix: Int64
        let size: UInt64
        let reloadNonce: UInt64
    }

    @ObservationIgnored private var htmlReloadNonce: UInt64 = 0

    private static let markdownBridgeHandlerName = "nyaPreview"
    private static let hostStateHandlerName = "nyaHostState"
    public static let minZoom: Double = 0.5
    public static let maxZoom: Double = 3.0

    public init(backend: any FileBackendProtocol) {
        self.appAssetHandler = PreviewAppAssetSchemeHandler()
        self.fileSchemeHandler = RemoteFileSchemeHandler(backend: backend)

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(appAssetHandler, forURLScheme: PreviewAppAssetSchemeHandler.scheme)
        config.setURLSchemeHandler(fileSchemeHandler, forURLScheme: RemoteFileSchemeHandler.scheme)

        #if !os(macOS)
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        #endif

        // Isolated `.defaultClient` content-world observer for text selection & editable/media focus.
        // Invisible to page scripts and remains active even when HTML JavaScript is disabled!
        let hostStateScriptSource = """
        (function() {
          if (window.__nyaHostStateInstalled) return;
          window.__nyaHostStateInstalled = true;
          function post(msg) {
            try { window.webkit.messageHandlers.nyaHostState.postMessage(msg); } catch (_) {}
          }
          function classifyFocus(el) {
            if (!el) return { editable: false, media: false };
            var tag = (el.tagName || '').toLowerCase();
            var editable = (tag === 'input' || tag === 'textarea' || tag === 'select' || !!el.isContentEditable);
            var media = (tag === 'video' || tag === 'audio');
            return { editable: editable, media: media };
          }
          var lastEditable = false;
          var lastMedia = false;
          function syncFocus() {
            var st = classifyFocus(document.activeElement);
            if (st.editable !== lastEditable || st.media !== lastMedia) {
              lastEditable = st.editable;
              lastMedia = st.media;
              post({ type: 'focusState', editable: st.editable, media: st.media });
            }
          }
          document.addEventListener('focusin', syncFocus, true);
          document.addEventListener('focusout', function() { setTimeout(syncFocus, 0); }, true);
          var lastSel = false;
          document.addEventListener('selectionchange', function() {
            var sel = window.getSelection();
            var has = !!(sel && !sel.isCollapsed && String(sel).length > 0);
            if (has !== lastSel) {
              lastSel = has;
              post({ type: 'selection', hasSelection: has });
            }
          });
        })();
        """
        let hostStateScript = WKUserScript(
            source: hostStateScriptSource,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true,
            in: .defaultClient
        )
        config.userContentController.addUserScript(hostStateScript)

        let wv = WKWebView(frame: .zero, configuration: config)
        #if canImport(AppKit)
        wv.setValue(false, forKey: "drawsBackground")
        #else
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.backgroundColor = .clear
        wv.isFindInteractionEnabled = true
        #endif
        #if DEBUG
        wv.isInspectable = true
        #endif

        self.webView = wv
        super.init()

        let markdownProxy = WeakScriptMessageProxy(target: self, channel: .markdownPage)
        let hostStateProxy = WeakScriptMessageProxy(target: self, channel: .hostState)
        config.userContentController.add(markdownProxy, contentWorld: .page, name: Self.markdownBridgeHandlerName)
        config.userContentController.add(hostStateProxy, contentWorld: .defaultClient, name: Self.hostStateHandlerName)
        wv.navigationDelegate = self
        wv.uiDelegate = self

        installKVO()
    }

    deinit {
        markdownExtractTask?.cancel()
        progressObservation?.invalidate()
        loadingObservation?.invalidate()
        backObservation?.invalidate()
        forwardObservation?.invalidate()
        fileSchemeHandler.cancelAllTasks()
    }

    private func installKVO() {
        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
            let p = wv.estimatedProgress
            Task { @MainActor [weak self] in
                self?.estimatedProgress = p
            }
        }
        loadingObservation = webView.observe(\.isLoading, options: [.new]) { [weak self] wv, _ in
            let loading = wv.isLoading
            Task { @MainActor [weak self] in
                self?.isLoading = loading
            }
        }
        backObservation = webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.syncHistoryAvailability()
            }
        }
        forwardObservation = webView.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.syncHistoryAvailability()
            }
        }
    }

    // MARK: - Markdown Rendering Pipeline

    public func renderMarkdown(
        markdown: String,
        nodeId: String,
        path: String,
        documentDirectory: String,
        isDark: Bool,
        fontSize: CGFloat,
        fontFamily: String,
        forceReload: Bool = false
    ) {
        let key = MarkdownRenderKey(
            nodeId: nodeId,
            path: path,
            textHash: markdown.hashValue,
            textLength: markdown.utf8.count
        )

        if !forceReload && mode == .markdown && lastMarkdownRenderKey == key {
            updateMarkdownAppearance(isDark: isDark, fontSize: fontSize, fontFamily: fontFamily)
            return
        }

        let switchedDocument = (lastMarkdownRenderKey?.path != path || lastMarkdownRenderKey?.nodeId != nodeId || mode != .markdown)
        let needsShellLoad = (mode != .markdown || (!isMarkdownShellReady && !isLoadingMarkdownShell))
        mode = .markdown
        currentNodeId = nodeId
        currentDocumentDirectory = documentDirectory
        lastMarkdownRenderKey = key
        lastHTMLRenderKey = nil
        resetTransientInteractionState(resetZoomAndFind: switchedDocument)
        configureCanvasBackground(forHTML: false)
        syncHistoryAvailability()

        if switchedDocument || forceReload {
            fileSchemeHandler.clearRangeCaches()
        }

        // Cancel in-flight requests and previous background asset extraction before registering fresh grants.
        markdownExtractTask?.cancel()
        markdownRenderGeneration &+= 1
        let gen = markdownRenderGeneration
        if let prevToken = activeScopeToken {
            fileSchemeHandler.cancelTasks(forScopeToken: prevToken)
            fileSchemeHandler.unregisterScope(token: prevToken)
            activeScopeToken = nil
        }

        if needsShellLoad && !isLoadingMarkdownShell {
            isMarkdownShellReady = false
            isLoadingMarkdownShell = true
            activeShellNavigation = webView.load(URLRequest(url: PreviewAppAssetSchemeHandler.markdownShellURL))
        }

        let newToken = UUID().uuidString.lowercased()
        let mdCopy = markdown
        let dirCopy = documentDirectory
        let nidCopy = nodeId
        let fontCopy = fontFamily
        let fontSizeVal = Double(fontSize)

        let finishWithExtraction: @MainActor (MarkdownAssetExtractor.ExtractionResult) -> Void = { [weak self] extracted in
            guard let self, self.markdownRenderGeneration == gen, self.mode == .markdown else { return }
            let registeredToken = self.fileSchemeHandler.registerScope(
                token: newToken,
                nodeId: nidCopy,
                rootDirectory: dirCopy,
                allowDirectoryAccess: false,
                explicitGrants: extracted.grants
            )
            self.activeScopeToken = registeredToken
            self.grantedURLToRemotePath = extracted.grantedURLToRemotePath

            let payload: [String: Any] = [
                "markdown": mdCopy,
                "isDark": isDark,
                "fontSize": fontSizeVal,
                "fontFamily": fontCopy,
                "assetMap": extracted.assetMap,
            ]
            self.lastMarkdownPayload = payload

            if self.isMarkdownShellReady {
                self.pendingMarkdownPayload = nil
                self.invokeMarkdownRender(payload)
            } else {
                self.pendingMarkdownPayload = payload
                if !self.isLoadingMarkdownShell {
                    self.isLoadingMarkdownShell = true
                    self.activeShellNavigation = self.webView.load(URLRequest(url: PreviewAppAssetSchemeHandler.markdownShellURL))
                }
            }
        }

        // Small documents extract in <0.1ms synchronously; large documents run off the main thread.
        if markdown.utf8.count <= 32_768 {
            let extracted = MarkdownAssetExtractor.extract(
                markdown: mdCopy,
                documentDirectory: dirCopy,
                scopeToken: newToken
            )
            finishWithExtraction(extracted)
        } else {
            markdownExtractTask = Task {
                let extracted = await Task.detached(priority: .userInitiated) {
                    MarkdownAssetExtractor.extract(
                        markdown: mdCopy,
                        documentDirectory: dirCopy,
                        scopeToken: newToken
                    )
                }.value
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    finishWithExtraction(extracted)
                }
            }
        }
    }

    public func updateMarkdownAppearance(isDark: Bool, fontSize: CGFloat, fontFamily: String) {
        guard mode == .markdown, isMarkdownShellReady else { return }
        let payload: [String: Any] = [
            "isDark": isDark,
            "fontSize": Double(fontSize),
            "fontFamily": fontFamily,
        ]
        webView.callAsyncJavaScript(
            "window.__nyaSetAppearance && window.__nyaSetAppearance(payload);",
            arguments: ["payload": payload],
            in: nil,
            in: .page,
            completionHandler: nil
        )
    }

    private func invokeMarkdownRender(_ payload: [String: Any]) {
        webView.callAsyncJavaScript(
            "window.__nyaRender && window.__nyaRender(payload);",
            arguments: ["payload": payload],
            in: nil,
            in: .page,
            completionHandler: nil
        )
    }

    // MARK: - HTML Preview Pipeline

    public func loadHTML(
        nodeId: String,
        path: String,
        documentDirectory: String,
        fileName: String,
        modifiedUnix: Int64,
        size: UInt64,
        javaScriptEnabled: Bool,
        forceReload: Bool = false
    ) {
        if forceReload {
            htmlReloadNonce &+= 1
        }
        let key = HTMLRenderKey(
            nodeId: nodeId,
            path: path,
            modifiedUnix: modifiedUnix,
            size: size,
            reloadNonce: htmlReloadNonce
        )

        if mode == .html && lastHTMLRenderKey == key && !forceReload {
            if htmlJavaScriptEnabled != javaScriptEnabled {
                setHTMLJavaScriptEnabled(javaScriptEnabled)
            }
            return
        }

        let switchedDocument = (lastHTMLRenderKey?.path != path || lastHTMLRenderKey?.nodeId != nodeId || mode != .html)
        markdownExtractTask?.cancel()
        markdownRenderGeneration &+= 1
        mode = .html
        htmlJavaScriptEnabled = javaScriptEnabled
        currentNodeId = nodeId
        currentDocumentDirectory = documentDirectory
        isMarkdownShellReady = false
        isLoadingMarkdownShell = false
        activeShellNavigation = nil
        pendingMarkdownPayload = nil
        lastMarkdownPayload = nil
        lastMarkdownRenderKey = nil
        lastHTMLRenderKey = key
        grantedURLToRemotePath = [:]
        resetTransientInteractionState(resetZoomAndFind: switchedDocument)
        configureCanvasBackground(forHTML: true)

        if let prevToken = activeScopeToken {
            fileSchemeHandler.cancelTasks(forScopeToken: prevToken)
            fileSchemeHandler.unregisterScope(token: prevToken)
        }
        if switchedDocument || forceReload {
            fileSchemeHandler.clearRangeCaches()
        }

        let normalizedDir = RemoteFileSchemeHandler.normalizePOSIXPath(documentDirectory)
        let allowDir = (normalizedDir != "/" && !RemoteFileSchemeHandler.isSensitivePath(normalizedDir))
        let entryURL: URL
        if allowDir {
            let token = fileSchemeHandler.registerScope(
                nodeId: nodeId,
                rootDirectory: documentDirectory,
                allowDirectoryAccess: true
            )
            activeScopeToken = token
            entryURL = RemoteFileSchemeHandler.makeScopedFileURL(token: token, fileName: fileName)
        } else {
            // Root `/` or sensitive directory: isolate to ONLY the explicitly opened HTML file.
            let token = fileSchemeHandler.registerScope(
                nodeId: nodeId,
                rootDirectory: documentDirectory,
                allowDirectoryAccess: false,
                explicitGrants: ["entry": path]
            )
            activeScopeToken = token
            entryURL = RemoteFileSchemeHandler.makeGrantedAssetURL(
                token: token,
                grantId: "entry",
                fileName: fileName.isEmpty ? "index.html" : fileName
            )
        }
        syncHistoryAvailability()
        webView.load(URLRequest(url: entryURL))
    }

    public func setHTMLJavaScriptEnabled(_ enabled: Bool) {
        guard htmlJavaScriptEnabled != enabled else { return }
        htmlJavaScriptEnabled = enabled
        if mode == .html {
            webView.reload()
        }
    }

    // MARK: - Navigation, Zoom, Find & Teardown Controls

    private func isHistoryItemInActiveScope(_ item: WKBackForwardListItem?) -> Bool {
        guard mode == .html,
              let token = activeScopeToken,
              let url = item?.url,
              url.scheme?.lowercased() == RemoteFileSchemeHandler.scheme,
              url.host?.lowercased() == token
        else { return false }
        return true
    }

    private func syncHistoryAvailability() {
        canGoBack = isHistoryItemInActiveScope(webView.backForwardList.backItem)
        canGoForward = isHistoryItemInActiveScope(webView.backForwardList.forwardItem)
    }

    public func goBack() {
        guard isHistoryItemInActiveScope(webView.backForwardList.backItem) else { return }
        webView.goBack()
    }

    public func goForward() {
        guard isHistoryItemInActiveScope(webView.backForwardList.forwardItem) else { return }
        webView.goForward()
    }

    /// Invalidates cached render keys and byte-range chunks so the next load fetches fresh content.
    public func invalidateRenderCache() {
        lastMarkdownRenderKey = nil
        lastHTMLRenderKey = nil
        htmlReloadNonce &+= 1
        fileSchemeHandler.clearRangeCaches()
    }

    public func reload() {
        fileSchemeHandler.clearRangeCaches()
        if mode == .html {
            webView.reload()
        } else if mode == .markdown, let payload = lastMarkdownPayload {
            if isMarkdownShellReady {
                invokeMarkdownRender(payload)
            } else if !isLoadingMarkdownShell {
                pendingMarkdownPayload = payload
                isLoadingMarkdownShell = true
                activeShellNavigation = webView.load(URLRequest(url: PreviewAppAssetSchemeHandler.markdownShellURL))
            }
        }
    }

    public func zoomIn() {
        setZoom(pageZoom * 1.15)
    }

    public func zoomOut() {
        setZoom(pageZoom / 1.15)
    }

    public func resetZoom() {
        setZoom(1.0)
    }

    public func setZoom(_ next: Double) {
        let clamped = min(max(next, Self.minZoom), Self.maxZoom)
        pageZoom = clamped
        webView.pageZoom = clamped
    }

    public func openFind() {
        #if canImport(AppKit)
        isFindBarVisible = true
        findFocusToken &+= 1
        #else
        if let interaction = webView.findInteraction {
            interaction.presentFindNavigator(showingReplace: false)
        }
        #endif
    }

    public func dismissFind() {
        #if canImport(AppKit)
        isFindBarVisible = false
        findNotFound = false
        clearWebSelectionHighlight()
        #else
        webView.findInteraction?.dismissFindNavigator()
        #endif
    }

    public func performFind(backwards: Bool = false) {
        let query = findQuery.trimmingCharacters(in: .newlines)
        guard !query.isEmpty else {
            findNotFound = false
            clearWebSelectionHighlight()
            return
        }
        let cfg = WKFindConfiguration()
        cfg.backwards = backwards
        cfg.caseSensitive = false
        cfg.wraps = true
        webView.find(query, configuration: cfg) { [weak self] result in
            Task { @MainActor [weak self] in
                self?.findNotFound = !result.matchFound
            }
        }
    }

    public func closeLightbox() {
        guard isLightboxOpen else { return }
        isLightboxOpen = false
        webView.callAsyncJavaScript(
            "window.__nyaCloseLightbox && window.__nyaCloseLightbox();",
            arguments: [:],
            in: nil,
            in: .page,
            completionHandler: nil
        )
    }

    /// Immediately stops active video/audio streams, cancels remote fetches, and clears state on close.
    public func stopAndClear() {
        markdownExtractTask?.cancel()
        markdownRenderGeneration &+= 1
        fileSchemeHandler.cancelAllTasks()
        if let prev = activeScopeToken {
            fileSchemeHandler.unregisterScope(token: prev)
            activeScopeToken = nil
        }
        grantedURLToRemotePath = [:]
        pendingMarkdownPayload = nil
        lastMarkdownPayload = nil
        lastMarkdownRenderKey = nil
        lastHTMLRenderKey = nil
        isMarkdownShellReady = false
        isLoadingMarkdownShell = false
        activeShellNavigation = nil
        resetTransientInteractionState(resetZoomAndFind: true)
        mode = .idle
        syncHistoryAvailability()
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
    }

    // MARK: - Internal Helpers

    private func resetTransientInteractionState(resetZoomAndFind: Bool) {
        isLightboxOpen = false
        isTextInputFocused = false
        isMediaControlFocused = false
        hasTextSelection = false
        if resetZoomAndFind {
            isFindBarVisible = false
            findQuery = ""
            findNotFound = false
            if abs(pageZoom - 1.0) > 0.001 {
                setZoom(1.0)
            }
        }
    }

    private func clearWebSelectionHighlight() {
        webView.callAsyncJavaScript(
            "window.getSelection && window.getSelection().removeAllRanges();",
            arguments: [:],
            in: nil,
            in: .defaultClient,
            completionHandler: nil
        )
    }

    private func configureCanvasBackground(forHTML: Bool) {
        #if canImport(AppKit)
        // HTML files often omit explicit backgrounds (assuming standard light web canvas);
        // keep drawsBackground = true for HTML so dark-mode macOS never yields black-on-black text.
        webView.setValue(forHTML, forKey: "drawsBackground")
        #else
        webView.isOpaque = forHTML
        webView.backgroundColor = forHTML ? .white : .clear
        webView.scrollView.backgroundColor = forHTML ? .white : .clear
        #endif
    }

    fileprivate enum BridgeChannel {
        case markdownPage
        case hostState
    }

    fileprivate func handleScriptMessage(_ message: WKScriptMessage, channel: BridgeChannel) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String
        else { return }

        switch channel {
        case .hostState:
            guard message.frameInfo.isMainFrame else { return }
            switch type {
            case "focusState":
                isTextInputFocused = (body["editable"] as? Bool) ?? false
                isMediaControlFocused = (body["media"] as? Bool) ?? false
            case "selection":
                hasTextSelection = (body["hasSelection"] as? Bool) ?? false
            default:
                break
            }

        case .markdownPage:
            // Strict origin & frame gate: ONLY the trusted offline Markdown shell (`nya-app://`)
            // in the main frame may invoke privileged Markdown preview actions.
            guard mode == .markdown,
                  message.frameInfo.isMainFrame,
                  message.frameInfo.request.url?.scheme?.lowercased() == PreviewAppAssetSchemeHandler.scheme
            else { return }

            switch type {
            case "ready":
                isLoadingMarkdownShell = false
                activeShellNavigation = nil
                isMarkdownShellReady = true
                if let pending = pendingMarkdownPayload {
                    pendingMarkdownPayload = nil
                    invokeMarkdownRender(pending)
                }

            case "lightbox":
                isLightboxOpen = (body["open"] as? Bool) ?? false

            case "copyText":
                if let text = body["text"] as? String {
                    let toast = (body["toast"] as? String) ?? "Copied"
                    onCopyText?(text, toast)
                }

            case "copyImage":
                let src = (body["src"] as? String) ?? ""
                let orig = (body["originalSrc"] as? String) ?? ""
                // Strip optional `#fragment` / `?query` so granted SVG/image URLs like
                // `nya-fs://tok/__grant__/g1/icon.svg#dark` still resolve cleanly.
                let srcWithoutFragment = src.split(separator: "#", maxSplits: 1).first.map(String.init) ?? src
                let srcBare = srcWithoutFragment.split(separator: "?", maxSplits: 1).first.map(String.init) ?? srcWithoutFragment
                if let remotePath = grantedURLToRemotePath[src]
                    ?? grantedURLToRemotePath[srcWithoutFragment]
                    ?? grantedURLToRemotePath[srcBare] {
                    onCopyRemoteImage?(currentNodeId, remotePath)
                } else if !orig.isEmpty,
                          let url = URL(string: orig),
                          let scheme = url.scheme?.lowercased(),
                          scheme == "http" || scheme == "https" {
                    onCopyText?(orig, "Copied image URL")
                }

            case "openLink":
                guard let href = body["href"] as? String, !href.isEmpty else { return }
                if let url = URL(string: href),
                   let scheme = url.scheme?.lowercased(),
                   scheme == "http" || scheme == "https" || scheme == "mailto" {
                    onOpenExternalURL?(url)
                } else if !MarkdownAssetExtractor.hasExplicitURISchemeOrFragment(href),
                          let resolved = MarkdownAssetExtractor.resolveRemotePath(href, documentDirectory: currentDocumentDirectory) {
                    onOpenRemoteFile?(currentNodeId, resolved)
                }

            default:
                break
            }
        }
    }
}

// MARK: - WKNavigationDelegate & WKUIDelegate

extension PreviewWebController: WKNavigationDelegate, WKUIDelegate {
    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        preferences.allowsContentJavaScript = (mode == .markdown) ? true : htmlJavaScriptEnabled

        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel, preferences)
            return
        }

        let scheme = url.scheme?.lowercased() ?? ""
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true

        // Allow internal app shell ONLY when in Markdown mode and targeting the exact shell URL
        // (prevents any untrusted link from navigating the shell to a 404 `nya-app://` path).
        if scheme == PreviewAppAssetSchemeHandler.scheme {
            let allowed = (mode == .markdown && url == PreviewAppAssetSchemeHandler.markdownShellURL)
            decisionHandler(allowed ? .allow : .cancel, preferences)
            return
        }

        // Allow blank reset only
        if scheme == "about" {
            decisionHandler(url.absoluteString == "about:blank" ? .allow : .cancel, preferences)
            return
        }

        // Handle scoped remote host files (`nya-fs://`)
        if scheme == RemoteFileSchemeHandler.scheme {
            if mode == .html {
                if isMainFrame && navigationAction.navigationType == .linkActivated {
                    if case .file(let nodeId, let remotePath, _) = fileSchemeHandler.resolveURL(url) {
                        let ext = (remotePath as NSString).pathExtension.lowercased()
                        let rawPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path
                        if ext == "html" || ext == "htm" || ext == "xhtml" || rawPath.hasSuffix("/") {
                            decisionHandler(.allow, preferences)
                        } else {
                            decisionHandler(.cancel, preferences)
                            onOpenRemoteFile?(nodeId, remotePath)
                        }
                        return
                    }
                }
                decisionHandler(.allow, preferences)
                return
            }
            decisionHandler(.cancel, preferences)
            return
        }

        // External web / mailto links:
        // - Main-frame user link clicks open in the system browser; silent redirects (`window.location` /
        //   `<meta http-equiv="refresh">` / form submits) are blocked so preview never navigates off-origin.
        // - Sub-frames are blocked by offline CSP + navigation policy.
        if scheme == "http" || scheme == "https" || scheme == "mailto" {
            if isMainFrame && navigationAction.navigationType == .linkActivated {
                onOpenExternalURL?(url)
            }
            decisionHandler(.cancel, preferences)
            return
        }

        decisionHandler(.cancel, preferences)
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        syncHistoryAvailability()
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if navigation === activeShellNavigation {
            activeShellNavigation = nil
        }
        syncHistoryAvailability()
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        isLoading = false
        if navigation === activeShellNavigation {
            activeShellNavigation = nil
            if mode == .markdown && !isMarkdownShellReady {
                isLoadingMarkdownShell = false
            }
        }
        syncHistoryAvailability()
    }

    public func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: any Error
    ) {
        isLoading = false
        if navigation === activeShellNavigation {
            activeShellNavigation = nil
            if mode == .markdown && !isMarkdownShellReady {
                isLoadingMarkdownShell = false
            }
        }
        syncHistoryAvailability()
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isMarkdownShellReady = false
        isLoadingMarkdownShell = false
        activeShellNavigation = nil
        resetTransientInteractionState(resetZoomAndFind: false)
        if mode == .markdown, let payload = lastMarkdownPayload {
            pendingMarkdownPayload = payload
            isLoadingMarkdownShell = true
            activeShellNavigation = webView.load(URLRequest(url: PreviewAppAssetSchemeHandler.markdownShellURL))
        } else if mode == .html {
            webView.reload()
        }
    }

    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // Match `decidePolicyFor` security gates: only explicit user link clicks may open external
        // URLs (blocking JS `window.open(...)` exfiltration), and `nya-fs://` popups are strictly
        // restricted to HTML preview mode.
        guard navigationAction.navigationType == .linkActivated,
              let url = navigationAction.request.url
        else {
            return nil
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "http" || scheme == "https" || scheme == "mailto" {
            onOpenExternalURL?(url)
        } else if mode == .html,
                  scheme == RemoteFileSchemeHandler.scheme,
                  case .file(let nodeId, let remotePath, _) = fileSchemeHandler.resolveURL(url) {
            let ext = (remotePath as NSString).pathExtension.lowercased()
            if ext == "html" || ext == "htm" || ext == "xhtml" {
                webView.load(navigationAction.request)
            } else {
                onOpenRemoteFile?(nodeId, remotePath)
            }
        }
        return nil
    }

    public func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        decisionHandler(.deny)
    }
}

// MARK: - Weak WKScriptMessageHandler Proxy

private final class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var target: PreviewWebController?
    let channel: PreviewWebController.BridgeChannel

    init(target: PreviewWebController, channel: PreviewWebController.BridgeChannel) {
        self.target = target
        self.channel = channel
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.handleScriptMessage(message, channel: channel)
    }
}

// MARK: - Cross-Platform SwiftUI Host & macOS Find Bar

struct PreviewWebViewHost: View {
    @Bindable var controller: PreviewWebController
    var showProgressBar: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            if controller.isFindBarVisible {
                MacWebFindBar(controller: controller)
                Divider().opacity(0.6)
            }
            #endif

            ZStack(alignment: .top) {
                PlatformWebViewContainer(webView: controller.webView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if showProgressBar && controller.isLoading && controller.estimatedProgress < 0.99 {
                    GeometryReader { geo in
                        Rectangle()
                            .fill(Color.accentColor)
                            .frame(
                                width: max(12, geo.size.width * controller.estimatedProgress),
                                height: 2
                            )
                            .animation(.easeOut(duration: 0.16), value: controller.estimatedProgress)
                    }
                    .frame(height: 2)
                    .allowsHitTesting(false)
                }
            }
        }
    }
}

#if canImport(AppKit)
private struct PlatformWebViewContainer: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView {
        webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

private struct MacWebFindBar: View {
    @Bindable var controller: PreviewWebController
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Find in Page…", text: $controller.findQuery)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .focused($isFocused)
                    .onSubmit {
                        controller.performFind(backwards: false)
                    }
                    .onChange(of: controller.findQuery) { _, _ in
                        controller.performFind(backwards: false)
                    }
                if controller.findNotFound && !controller.findQuery.isEmpty {
                    Text("Not found")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                if !controller.findQuery.isEmpty {
                    Button {
                        controller.findQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(controller.findNotFound ? Color.orange.opacity(0.6) : Color.primary.opacity(0.12), lineWidth: 0.75)
            )
            .frame(maxWidth: 300)

            HStack(spacing: 2) {
                Button {
                    controller.performFind(backwards: true)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.caption.weight(.semibold))
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Previous Match (⇧⌘G)")

                Button {
                    controller.performFind(backwards: false)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Next Match (⌘G)")
            }

            Spacer(minLength: 8)

            Button("Done") {
                controller.dismissFind()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
        .onAppear { isFocused = true }
        .onChange(of: controller.findFocusToken) { _, _ in
            isFocused = true
        }
    }
}
#else
private struct PlatformWebViewContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#endif

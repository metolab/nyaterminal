import CoreGraphics
import Foundation
import ImageIO
import NyaCore
@testable import NyaFilesUI
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import XCTest

#if canImport(AppKit)
import AppKit
#endif

private func makeSolidPNG(width: Int, height: Int) -> Data {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(red: 0.15, green: 0.65, blue: 0.92, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let cgImage = ctx.makeImage()!

    let mutableData = NSMutableData()
    let dest = CGImageDestinationCreateWithData(mutableData, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cgImage, nil)
    CGImageDestinationFinalize(dest)
    return mutableData as Data
}

// MARK: - 1. Offline Assets, Byte-Range Cache, Sandbox & Extractor Unit Tests

final class RichPreviewInfraTests: XCTestCase {
    func testOfflinePreviewWebAssetsLoadAndInflateCleanly() {
        let handler = PreviewAppAssetSchemeHandler()

        let shell = handler.loadAsset(relativePath: "markdown.html")
        XCTAssertNotNil(shell)
        XCTAssertTrue(shell?.mimeType.contains("text/html") == true)
        XCTAssertTrue(String(data: shell!.data, encoding: .utf8)?.contains("markdown-viewer.js") == true)

        let viewerCSS = handler.loadAsset(relativePath: "assets/viewer.css")
        XCTAssertNotNil(viewerCSS)
        XCTAssertTrue(viewerCSS?.mimeType.contains("text/css") == true)

        let katexCSS = handler.loadAsset(relativePath: "assets/katex.min.css")
        XCTAssertNotNil(katexCSS)

        let katexFont = handler.loadAsset(relativePath: "assets/fonts/KaTeX_Main-Regular.woff2")
        XCTAssertNotNil(katexFont)
        XCTAssertEqual(katexFont?.mimeType, "font/woff2")

        // Transparent raw-deflate inflation for `.z` bundles
        let viewerJS = handler.loadAsset(relativePath: "assets/markdown-viewer.js")
        XCTAssertNotNil(viewerJS)
        XCTAssertTrue(viewerJS?.mimeType.contains("javascript") == true)
        XCTAssertTrue(String(data: viewerJS!.data, encoding: .utf8)?.contains("__nyaRender") == true)

        let mermaidJS = handler.loadAsset(relativePath: "assets/mermaid.min.js")
        XCTAssertNotNil(mermaidJS)
        XCTAssertGreaterThan(mermaidJS?.data.count ?? 0, 1_000_000)

        // Path traversal & null bytes must be rejected
        XCTAssertNil(handler.loadAsset(relativePath: "../Package.swift"))
        XCTAssertNil(handler.loadAsset(relativePath: "assets/../../etc/passwd"))
        XCTAssertNil(handler.loadAsset(relativePath: "assets/viewer.css\0.png"))
    }

    func testByteRangeParserAndRemoteByteRangeCacheCoalescingAndZeroByteFile() async throws {
        XCTAssertEqual(
            ByteRangeParser.parse(header: "bytes=0-1", totalSize: 1000),
            .valid(HTTPByteRange(start: 0, endInclusive: 1))
        )
        XCTAssertEqual(
            ByteRangeParser.parse(header: "bytes=100-", totalSize: 10_000_000, maxOpenEndedLength: 1024),
            .valid(HTTPByteRange(start: 100, endInclusive: 1123))
        )
        XCTAssertEqual(
            ByteRangeParser.parse(header: "bytes=-50", totalSize: 1000),
            .valid(HTTPByteRange(start: 950, endInclusive: 999))
        )
        XCTAssertEqual(
            ByteRangeParser.parse(header: "bytes=1000-", totalSize: 1000),
            .unsatisfiable
        )
        XCTAssertEqual(
            ByteRangeParser.parse(header: "bytes=50-10", totalSize: 1000),
            .invalid
        )

        // RemoteByteRangeCache serves aligned chunks and avoids duplicate backend reads on cache hits
        let backend = MockFileBackend()
        let payload = Data((0..<20_000).map { UInt8($0 & 0xFF) })
        backend.putFile(nodeId: "host-a", path: "/media/stream.bin", data: payload)
        backend.putFile(nodeId: "host-a", path: "/media/empty.bin", data: Data())

        let cache = RemoteByteRangeCache(
            backend: backend,
            nodeId: "host-a",
            remotePath: "/media/stream.bin",
            knownTotalSize: UInt64(payload.count),
            chunkSize: 4096,
            maxCachedChunks: 8
        )

        let first = try await cache.readRange(start: 3000, endInclusive: 6000)
        XCTAssertEqual(first.totalSize, 20_000)
        XCTAssertEqual(first.data, payload[3000...6000])
        let readsAfterFirst = backend.readRangeCalls
        XCTAssertEqual(readsAfterFirst, 2, "Should fetch chunks 0 and 1 across boundary")

        // Second overlapping read inside chunks 0 and 1 must hit LRU cache with 0 backend RPCs
        let second = try await cache.readRange(start: 3500, endInclusive: 5000)
        XCTAssertEqual(second.data, payload[3500...5000])
        XCTAssertEqual(backend.readRangeCalls, readsAfterFirst)

        // 0-byte file probes totalSize once and does not re-probe on repeated calls
        let emptyCache = RemoteByteRangeCache(backend: backend, nodeId: "host-a", remotePath: "/media/empty.bin")
        let emptySize1 = try await emptyCache.resolveTotalSize()
        let callsAfterEmptyProbe = backend.readRangeCalls
        let emptySize2 = try await emptyCache.resolveTotalSize()
        XCTAssertEqual(emptySize1, 0)
        XCTAssertEqual(emptySize2, 0)
        XCTAssertEqual(backend.readRangeCalls, callsAfterEmptyProbe)
    }

    func testRemoteFileSchemeHandlerSandboxSensitiveDotPathsAndGrants() {
        let backend = MockFileBackend()
        let handler = RemoteFileSchemeHandler(backend: backend)

        // 1. HTML directory-scoped mount
        let htmlToken = handler.registerScope(
            nodeId: "host-a",
            rootDirectory: "/srv/site",
            allowDirectoryAccess: true
        )

        XCTAssertEqual(
            handler.resolveURL(URL(string: "nya-fs://\(htmlToken)/index.html")!),
            .file(nodeId: "host-a", remotePath: "/srv/site/index.html")
        )
        XCTAssertEqual(
            handler.resolveURL(URL(string: "nya-fs://\(htmlToken)/assets/app.js")!),
            .file(nodeId: "host-a", remotePath: "/srv/site/assets/app.js")
        )
        XCTAssertEqual(
            handler.resolveURL(URL(string: "nya-fs://\(htmlToken)/sub/")!),
            .file(nodeId: "host-a", remotePath: "/srv/site/sub/index.html")
        )
        // Percent-encoded traversal must be blocked with 403
        XCTAssertEqual(
            handler.resolveURL(URL(string: "nya-fs://\(htmlToken)/%2e%2e/%2e%2e/etc/passwd")!),
            .forbidden
        )
        XCTAssertEqual(
            handler.resolveURL(URL(string: "nya-fs://\(htmlToken)/sub/%2e%2e/%2e%2e/.ssh/id_rsa")!),
            .forbidden
        )
        // Sensitive credential dot-paths inside mounted directory must be blocked with 403
        XCTAssertEqual(
            handler.resolveURL(URL(string: "nya-fs://\(htmlToken)/.ssh/id_rsa")!),
            .forbidden
        )
        XCTAssertEqual(
            handler.resolveURL(URL(string: "nya-fs://\(htmlToken)/.env")!),
            .forbidden
        )
        XCTAssertEqual(
            handler.resolveURL(URL(string: "nya-fs://\(htmlToken)/.env.local")!),
            .forbidden
        )
        XCTAssertEqual(
            handler.resolveURL(URL(string: "nya-fs://\(htmlToken)/.git/config")!),
            .forbidden
        )

        // 2. Remote tilde root must remain lexical without touching local macOS CWD
        let tildeToken = handler.registerScope(
            nodeId: "host-a",
            rootDirectory: "~/reports",
            allowDirectoryAccess: true
        )
        XCTAssertEqual(
            handler.resolveURL(URL(string: "nya-fs://\(tildeToken)/chart.js")!),
            .file(nodeId: "host-a", remotePath: "~/reports/chart.js")
        )

        // 3. Markdown grant-only mount blocks direct directory reads while permitting static grants
        let mdToken = handler.registerScope(
            nodeId: "host-a",
            rootDirectory: "/repo/docs",
            allowDirectoryAccess: false,
            explicitGrants: ["g1": "/repo/assets/logo.svg"]
        )
        XCTAssertEqual(
            handler.resolveURL(URL(string: "nya-fs://\(mdToken)/__grant__/g1/logo.svg")!),
            .file(nodeId: "host-a", remotePath: "/repo/assets/logo.svg")
        )
        XCTAssertEqual(
            handler.resolveURL(URL(string: "nya-fs://\(mdToken)/__grant__/g999/other.png")!),
            .forbidden
        )
        XCTAssertEqual(
            handler.resolveURL(URL(string: "nya-fs://\(mdToken)/secret.env")!),
            .forbidden
        )
    }

    func testPreviewItemLexicalParentDirectoryPreservesRemoteTildePaths() {
        let tildeItem = PreviewItem(nodeId: "host-a", path: "~/docs/guide.md")
        XCTAssertEqual(tildeItem.parentDirectory, "~/docs")
        XCTAssertEqual(tildeItem.name, "guide.md")

        let homeRootItem = PreviewItem(nodeId: "host-a", path: "~/index.html")
        XCTAssertEqual(homeRootItem.parentDirectory, "~")
        XCTAssertEqual(homeRootItem.name, "index.html")

        let rootFile = PreviewItem(nodeId: "host-a", path: "/README.md")
        XCTAssertEqual(rootFile.parentDirectory, "/")
        XCTAssertEqual(rootFile.name, "README.md")
    }

    func testMarkdownAssetExtractorHandlesEdgeCasesEntitiesEscapesAndTrailingBackslash() {
        let md = """
        ![Hero](./img/hero.png "Title")
        ![Spaced](<./my photo.jpg>)
        ![Escaped](./img\\(1\\).png)
        ![Parent SVG](../assets/arch.svg)
        ![Absolute](/tmp/chart.png)
        ![Tilde](~/Desktop/shot.webp)
        ![Video](./clips/demo.mp4)
        ![External](https://example.com/badge.svg)
        ![Tel](tel:+123456)
        ![Data](data:image/png;base64,AAAA)
        ![Ref][logo]

        [logo]: ./brand/logo.gif

        <img src="./a&amp;b.png" width="200">
        <video poster="./thumb.jpg"><source src="./movie.mov" type="video/quicktime"></video>
        <picture>
          <source media="(prefers-color-scheme: dark)" srcset="../dark.png 1x, ../dark@2x.png 2x">
          <img src="../light.png">
        </picture>

        ```markdown
        ![IgnoredInCodeFence](./should-not-be-granted.png)
        <img src="./also-ignored.png">
        ```
        """

        let extracted = MarkdownAssetExtractor.extract(
            markdown: md,
            documentDirectory: "/repo/docs",
            scopeToken: "tok123"
        )

        let grantedPaths = Set(extracted.grants.values)
        XCTAssertTrue(grantedPaths.contains("/repo/docs/img/hero.png"))
        XCTAssertTrue(grantedPaths.contains("/repo/docs/my photo.jpg"))
        XCTAssertTrue(grantedPaths.contains("/repo/docs/img(1).png"))
        XCTAssertTrue(grantedPaths.contains("/repo/assets/arch.svg"))
        XCTAssertTrue(grantedPaths.contains("/tmp/chart.png"))
        XCTAssertTrue(grantedPaths.contains("~/Desktop/shot.webp"))
        XCTAssertTrue(grantedPaths.contains("/repo/docs/clips/demo.mp4"))
        XCTAssertTrue(grantedPaths.contains("/repo/docs/brand/logo.gif"))
        XCTAssertTrue(grantedPaths.contains("/repo/docs/a&b.png"))
        XCTAssertTrue(grantedPaths.contains("/repo/docs/thumb.jpg"))
        XCTAssertTrue(grantedPaths.contains("/repo/docs/movie.mov"))
        XCTAssertTrue(grantedPaths.contains("/repo/dark.png"))
        XCTAssertTrue(grantedPaths.contains("/repo/dark@2x.png"))
        XCTAssertTrue(grantedPaths.contains("/repo/light.png"))

        // External, unknown schemes, data URI, and fenced code examples must NOT be granted
        XCTAssertFalse(grantedPaths.contains { $0.contains("should-not-be-granted") })
        XCTAssertFalse(grantedPaths.contains { $0.contains("also-ignored") })
        XCTAssertFalse(grantedPaths.contains { $0.contains("tel:") })
        XCTAssertNil(extracted.assetMap["https://example.com/badge.svg"])
        XCTAssertNil(extracted.assetMap["data:image/png;base64,AAAA"])

        // Preserves filename extension in granted URLs for WebKit/AVFoundation media sniffing
        let videoURL = extracted.assetMap["./clips/demo.mp4"]
        XCTAssertTrue(videoURL?.hasPrefix("nya-fs://tok123/__grant__/") == true)
        XCTAssertTrue(videoURL?.hasSuffix("/demo.mp4") == true)

        // Trailing backslash inside truncated image destination must NEVER crash (C3 regression)
        let truncated1 = MarkdownAssetExtractor.extract(markdown: "![a](b\\", documentDirectory: "/repo", scopeToken: "tok")
        XCTAssertEqual(truncated1.grants.count, 1)
        let truncated2 = MarkdownAssetExtractor.extract(markdown: "![a\\](<b\\", documentDirectory: "/repo", scopeToken: "tok")
        XCTAssertEqual(truncated2.grants.count, 0)
    }

    func testHTMLAndMarkdownClassification() {
        XCTAssertEqual(FileClassification.classify(name: "index.html", isDirectory: false), .html)
        XCTAssertEqual(FileClassification.classify(name: "report.HTM", isDirectory: false), .html)
        XCTAssertEqual(FileClassification.classify(name: "page.xhtml", isDirectory: false), .html)
        XCTAssertTrue(FileCategory.html.isTextLike)
        XCTAssertEqual(FileClassification.languageDisplayName(for: "notes.mkdn"), "Markdown")
    }
}

// MARK: - 2. Real WKWebView Integration, Security, Lifecycle & Save Sheet Tests

#if canImport(AppKit)
@MainActor
final class RichPreviewWebViewIntegrationTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("nt-rich-prev-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        super.tearDown()
    }

    func testHTMLPreviewAssetsSandboxBridgeIsolationRedirectsRangeReloadAndJSDisabledSelection() async throws {
        let backend = MockFileBackend()
        let png = makeSolidPNG(width: 32, height: 24)
        let html = """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <link rel="stylesheet" href="./style.css">
        </head>
        <body>
          <h1 id="title">Report V1</h1>
          <div id="js-status">static-only</div>
          <img id="logo" src="./assets/logo.png">
          <a id="sublink" href="./page2.html">Page 2</a>
          <script src="./assets/app.js"></script>
        </body>
        </html>
        """
        let page2 = "<!doctype html><html><body><h1 id='p2'>Second Page</h1></body></html>"
        let page3 = "<!doctype html><html><body><h1 id='p3'>Separate File</h1></body></html>"
        let css = "#title { color: rgb(220, 40, 60); }"
        let js = "document.getElementById('js-status').textContent = 'js-executed';"

        backend.putFile(nodeId: "host-a", path: "/site/index.html", data: Data(html.utf8), modifiedUnix: 1)
        backend.putFile(nodeId: "host-a", path: "/site/page2.html", data: Data(page2.utf8), modifiedUnix: 1)
        backend.putFile(nodeId: "host-a", path: "/site/other.html", data: Data(page3.utf8), modifiedUnix: 1)
        backend.putFile(nodeId: "host-a", path: "/site/style.css", data: Data(css.utf8), modifiedUnix: 1)
        backend.putFile(nodeId: "host-a", path: "/site/assets/app.js", data: Data(js.utf8), modifiedUnix: 1)
        backend.putFile(nodeId: "host-a", path: "/site/assets/logo.png", data: png, modifiedUnix: 1)
        backend.putFile(nodeId: "host-a", path: "/site/.env", data: Data("API_KEY=SECRET".utf8), modifiedUnix: 1)
        backend.putFile(nodeId: "host-a", path: "/etc/secret.txt", data: Data("TOP_SECRET".utf8), modifiedUnix: 1)

        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache")))
        let session = PreviewSession(
            backend: backend,
            materializer: mat,
            transferService: FileTransferService(backend: backend, materializer: mat),
            clipboardService: FileClipboardService(materializer: mat),
            preferences: AppPreferences()
        )
        let item1 = PreviewItem(nodeId: "host-a", path: "/site/index.html", size: UInt64(html.utf8.count), modifiedUnix: 1)
        let item2 = PreviewItem(nodeId: "host-a", path: "/site/other.html", size: UInt64(page3.utf8.count), modifiedUnix: 1)

        let panel = makeHostPanel(session: session)
        defer {
            session.cancelAll()
            panel.close()
        }

        session.open(items: [item1, item2], selected: item1)
        try await waitUntil {
            if case .text(let t) = session.contentState { return t.isHTML && t.supportsRenderedMode }
            return false
        }

        // 1. HTML + relative CSS + relative JS + relative PNG load over `nya-fs://`
        try await waitUntil(timeoutSec: 8.0) { [weak session] in
            guard let wv = session?.activeWebController?.webView else { return false }
            let val = try? await wv.evaluateJavaScript("""
                (function() {
                  var st = document.getElementById('js-status');
                  var img = document.getElementById('logo');
                  var h1 = document.getElementById('title');
                  if (!st || !img || !h1) return false;
                  return st.textContent === 'js-executed'
                    && img.complete && img.naturalWidth === 32
                    && getComputedStyle(h1).color === 'rgb(220, 40, 60)';
                })()
            """)
            return (val as? Bool) == true
        }

        // 2. C1 security check: untrusted HTML page CANNOT invoke Markdown `nyaPreview` bridge!
        var bridgeCalled = false
        session.webController.onCopyText = { _, _ in bridgeCalled = true }
        _ = try? await session.webController.webView.evaluateJavaScript("""
            window.webkit?.messageHandlers?.nyaPreview?.postMessage({ type: 'copyText', text: 'pwned' });
            window.webkit?.messageHandlers?.nyaPreview?.postMessage({ type: 'openLink', href: '/etc/secret.txt' });
        """)
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertFalse(bridgeCalled, "Untrusted HTML page must never trigger Markdown bridge actions")
        XCTAssertEqual(session.currentItem?.path, "/site/index.html")

        // 3. C2 security check: silent main-frame external redirect is blocked, and `.env` / traversal are blocked
        let sandboxCheck = try await session.webController.webView.callAsyncJavaScript(
            """
            const r1 = await fetch('/%2e%2e/%2e%2e/etc/secret.txt');
            const b1 = await r1.text();
            const r2 = await fetch('/.env');
            const b2 = await r2.text();
            return {
              s1: r1.status, leaked1: b1.includes('TOP_SECRET'),
              s2: r2.status, leaked2: b2.includes('API_KEY')
            };
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? [String: Any]
        XCTAssertTrue((sandboxCheck?["s1"] as? Int) == 403 || (sandboxCheck?["s1"] as? Int) == 404)
        XCTAssertEqual(sandboxCheck?["leaked1"] as? Bool, false)
        XCTAssertEqual(sandboxCheck?["s2"] as? Int, 403)
        XCTAssertEqual(sandboxCheck?["leaked2"] as? Bool, false)

        _ = try? await session.webController.webView.evaluateJavaScript("window.location.href = 'https://example.com/';")
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(session.webController.webView.url?.scheme, "nya-fs", "Silent external main-frame redirects must be blocked")

        // 4. C4 live chunk-streamed HTTP 206 Partial Content inside WKWebView
        let rangeResult = try await session.webController.webView.callAsyncJavaScript(
            """
            const r = await fetch('./assets/logo.png', { headers: { Range: 'bytes=0-15' } });
            const buf = await r.arrayBuffer();
            return { status: r.status, byteLength: buf.byteLength, contentRange: r.headers.get('Content-Range') || '' };
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? [String: Any]
        XCTAssertEqual(rangeResult?["status"] as? Int, 206)
        XCTAssertEqual(rangeResult?["byteLength"] as? Int, 16)
        XCTAssertTrue((rangeResult?["contentRange"] as? String)?.hasPrefix("bytes 0-15/") == true)

        // 5. I1 cross-file backForwardList isolation: navigate index -> page2 (`canGoBack == true`),
        //    then switch to sibling `other.html` (`canGoBack` MUST drop to `false`!)
        _ = try? await session.webController.webView.evaluateJavaScript("document.getElementById('sublink').click();")
        try await waitUntil(timeoutSec: 5.0) { [weak session] in
            guard let web = session?.activeWebController else { return false }
            let h1 = try? await web.webView.evaluateJavaScript("document.getElementById('p2')?.textContent || ''")
            return (h1 as? String) == "Second Page" && web.canGoBack
        }
        session.goNext()
        try await waitUntil(timeoutSec: 5.0) { [weak session] in
            guard let web = session?.activeWebController else { return false }
            let h1 = try? await web.webView.evaluateJavaScript("document.getElementById('p3')?.textContent || ''")
            return (h1 as? String) == "Separate File"
        }
        XCTAssertFalse(session.webController.canGoBack, "Switching to another HTML file must not allow going back to a dead token")

        // 6. I2 reload picks up mutated remote HTML content (even with unchanged size/mtime)
        let updatedPage3 = "<!doctype html><html><body><h1 id='p3'>Reloaded File</h1></body></html>"
        backend.putFile(nodeId: "host-a", path: "/site/other.html", data: Data(updatedPage3.utf8), modifiedUnix: 1)
        session.reloadCurrent()
        try await waitUntil(timeoutSec: 5.0) { [weak session] in
            guard let wv = session?.activeWebController?.webView else { return false }
            let h1 = try? await wv.evaluateJavaScript("document.getElementById('p3')?.textContent || ''")
            return (h1 as? String) == "Reloaded File"
        }

        // 7. Disabling JS reloads statically AND `.defaultClient` selection bridge STILL tracks selection (I4!)
        session.goPrevious()
        session.htmlJavaScriptEnabled = false
        try await waitUntil(timeoutSec: 5.0) { [weak session] in
            guard let wv = session?.activeWebController?.webView else { return false }
            let status = try? await wv.callAsyncJavaScript(
                "return document.getElementById('js-status')?.textContent || '';",
                arguments: [:],
                in: nil,
                contentWorld: .defaultClient
            )
            return (status as? String) == "static-only"
        }
        _ = try? await session.webController.webView.callAsyncJavaScript(
            """
            const range = document.createRange();
            range.selectNodeContents(document.getElementById('title'));
            const sel = window.getSelection();
            sel.removeAllRanges();
            sel.addRange(range);
            """,
            arguments: [:],
            in: nil,
            contentWorld: .defaultClient
        )
        try await waitUntil(timeoutSec: 3.0) { session.webController.hasTextSelection }
        XCTAssertTrue(session.webController.hasTextSelection, "Selection bridge in .defaultClient must work even with HTML JS disabled")

        // 8. Opening HTML with a highlightLine switches automatically to Source mode
        session.htmlJavaScriptEnabled = true
        session.documentMode = .rendered
        session.open(items: [item1], selected: item1, highlightLine: 5)
        try await waitUntil { session.documentMode == .source }
        XCTAssertEqual(session.documentMode, .source)
    }

    func testMarkdownMultimediaSourceTagsKaTeXMermaidDOMClobberingAndXSS() async throws {
        let backend = MockFileBackend()
        let png = makeSolidPNG(width: 48, height: 36)
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" width="64" height="64" viewBox="0 0 64 64">
          <circle cx="32" cy="32" r="28" fill="#3b82f6"/>
        </svg>
        """
        let md = """
        # nya-lightbox

        Costs $5 and $E = mc^2$ is famous. Shell echo $HOME/$USER and `$PATH` stay intact. Empty $$$$ does not swallow text.

        $$
        \\sqrt{x^2 + y^2}
        $$

        > [!TIP]
        > Multimedia and Mermaid work completely offline.

        - [x] Images and SVGs
        - [ ] Video and audio

        ![Local PNG](./pic.png)
        ![Parent SVG](../assets/icon.svg)
        ![Demo Clip](./demo.mp4)
        ![Voice Note](./tone.mp3)

        <img id="html-img" src="./pic.png" width="120" alt="HTML Image">
        <video id="src-video" controls><source src="./demo.mp4" type="video/mp4"></video>
        <picture><source srcset="./pic.png 1x"><img id="pic-img" src="./pic.png"></picture>
        <a id="bad-pct" href="#100%">percent anchor</a>
        <div id="spoof-mmd" class="nya-mermaid-card" data-mermaid="%ZZ">spoofed</div>

        ```mermaid
        flowchart LR
            A[Client] --> B[Daemon]
        ```

        ```mermaid
        graph TD
            A[Broken -->
        ```

        <script>window.__xssFired = 1;</script>
        <img src="x" onerror="window.__xssFired = 2;">
        <a href="javascript:window.__xssFired = 3">bad link</a>
        """

        backend.putFile(nodeId: "host-a", path: "/repo/docs/guide.md", data: Data(md.utf8), modifiedUnix: 10)
        backend.putFile(nodeId: "host-a", path: "/repo/docs/pic.png", data: png, modifiedUnix: 10)
        backend.putFile(nodeId: "host-a", path: "/repo/assets/icon.svg", data: Data(svg.utf8), modifiedUnix: 10)
        backend.putFile(nodeId: "host-a", path: "/repo/docs/demo.mp4", data: Data(repeating: 0x00, count: 128), modifiedUnix: 10)
        backend.putFile(nodeId: "host-a", path: "/repo/docs/tone.mp3", data: Data(repeating: 0x00, count: 64), modifiedUnix: 10)

        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache-md")))
        let session = PreviewSession(
            backend: backend,
            materializer: mat,
            transferService: FileTransferService(backend: backend, materializer: mat),
            clipboardService: FileClipboardService(materializer: mat),
            preferences: AppPreferences()
        )
        let item = PreviewItem(nodeId: "host-a", path: "/repo/docs/guide.md", size: UInt64(md.utf8.count), modifiedUnix: 10)

        let panel = makeHostPanel(session: session)
        defer {
            session.cancelAll()
            panel.close()
        }

        session.open(items: [item], selected: item)
        try await waitUntil {
            if case .text(let t) = session.contentState { return t.isMarkdown }
            return false
        }

        // Wait for Markdown render + offline lazy Mermaid SVG render + images + `<video><source>` + KaTeX!
        try await waitUntil(timeoutSec: 12.0) { [weak session] in
            guard let wv = session?.activeWebController?.webView else { return false }
            let ok = try? await wv.evaluateJavaScript("""
                (function() {
                  var root = document.getElementById('nya-root');
                  if (!root) return false;
                  var cards = root.querySelectorAll('.nya-mermaid-card');
                  if (cards.length !== 2) return false; // Spoofed div was stripped!
                  var validSvg = cards[0].querySelector('.nya-mermaid-viewport svg');
                  var errorVisible = !cards[1].querySelector('.nya-mermaid-error').hidden;
                  var pngImg = root.querySelector('#html-img');
                  var svgImg = Array.from(root.querySelectorAll('img')).find(i => (i.getAttribute('data-original-src') || '').includes('icon.svg'));
                  var hasVideo = !!root.querySelector('video[src*="demo.mp4"]');
                  var srcVideoSource = root.querySelector('#src-video source');
                  var srcVideoRewritten = !!srcVideoSource && (srcVideoSource.getAttribute('src') || '').startsWith('nya-fs://')
                    && srcVideoSource.getAttribute('data-original-src') === './demo.mp4';
                  var hasAudio = !!root.querySelector('audio[src*="tone.mp3"]');
                  var hasKaTeX = root.querySelectorAll('.katex').length === 2;
                  var bodyText = root.textContent || '';
                  var currencyAndShellIntact = bodyText.includes('Costs $5') && bodyText.includes('$HOME/$USER');
                  var hasEnvCode = Array.from(root.querySelectorAll('p code')).some(c => c.textContent === '$PATH');
                  var hasCallout = !!root.querySelector('.nya-callout-tip');
                  var hasTask = !!root.querySelector('.nya-task-item');
                  return !!validSvg && errorVisible
                    && pngImg && pngImg.complete && pngImg.naturalWidth === 48
                    && svgImg && svgImg.complete && svgImg.naturalWidth > 0
                    && hasVideo && srcVideoRewritten && hasAudio
                    && hasKaTeX && currencyAndShellIntact && hasEnvCode
                    && hasCallout && hasTask;
                })()
            """)
            return (ok as? Bool) == true
        }

        // Verify XSS was completely neutralized & malformed `#100%` click does not throw
        let xssCheck = try await session.webController.webView.evaluateJavaScript("""
            (function() {
              document.getElementById('bad-pct')?.click();
              var root = document.getElementById('nya-root');
              return {
                fired: window.__xssFired === undefined,
                scriptCount: root.querySelectorAll('script').length,
                jsLinks: root.querySelectorAll('a[href^="javascript:"]').length
              };
            })()
        """) as? [String: Any]
        XCTAssertEqual(xssCheck?["fired"] as? Bool, true)
        XCTAssertEqual(xssCheck?["scriptCount"] as? Int, 0)
        XCTAssertEqual(xssCheck?["jsLinks"] as? Int, 0)

        // Verify live theme switch updates both document theme and rendered Mermaid diagram
        session.webController.updateMarkdownAppearance(isDark: false, fontSize: 14, fontFamily: "JetBrains Mono")
        try await waitUntil(timeoutSec: 6.0) { [weak session] in
            guard let wv = session?.activeWebController?.webView else { return false }
            let ok = try? await wv.evaluateJavaScript("""
                (function() {
                  var card = document.querySelector('.nya-mermaid-card');
                  return document.documentElement.getAttribute('data-theme') === 'light'
                    && card && card.dataset.renderedTheme === 'light'
                    && !!card.querySelector('.nya-mermaid-viewport svg');
                })()
            """)
            return (ok as? Bool) == true
        }

        // Verify `# nya-lightbox` heading did NOT clobber lightbox overlay!
        _ = try await session.webController.webView.evaluateJavaScript(
            "document.querySelector('button[data-mmd-action=\"zoom\"]')?.click();"
        )
        try await waitUntil(timeoutSec: 3.0) { session.webController.isLightboxOpen }
        session.webController.closeLightbox()
        try await waitUntil(timeoutSec: 3.0) { !session.webController.isLightboxOpen }
    }

    /// C5 regression: verifies PreviewSession + PreviewWebController deallocate cleanly with zero retain cycles.
    func testPreviewSessionAndWebControllerDeallocateWithoutRetainCycle() async throws {
        weak var weakSession: PreviewSession?
        weak var weakController: PreviewWebController?

        do {
            let backend = MockFileBackend()
            backend.putFile(nodeId: "host-a", path: "/docs/a.md", data: Data("# Hello".utf8))
            let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache-rc")))
            let session = PreviewSession(
                backend: backend,
                materializer: mat,
                transferService: FileTransferService(backend: backend, materializer: mat),
                clipboardService: FileClipboardService(materializer: mat),
                preferences: AppPreferences()
            )
            weakSession = session
            weakController = session.webController
            session.webController.renderMarkdown(
                markdown: "# Hello",
                nodeId: "host-a",
                path: "/docs/a.md",
                documentDirectory: "/docs",
                isDark: true,
                fontSize: 13,
                fontFamily: "JetBrains Mono"
            )
            session.cancelAll()
        }

        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(weakSession, "PreviewSession must deallocate cleanly (no closure retain cycle with PreviewWebController)")
        XCTAssertNil(weakController, "PreviewWebController must deallocate cleanly with its owning PreviewSession")
    }

    /// Verifies Save sheet attached to floating preview panel stays strictly above `.floating` level.
    func testSavePanelSheetStaysAboveFloatingPreviewPanel() async throws {
        let panel = NSPanel(
            contentRect: NSRect(x: 120, y: 120, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.identifier = FilePreviewCoordinator.previewWindowIdentifier
        panel.orderFrontRegardless()
        defer { panel.close() }

        let savePanel = NSSavePanel()
        savePanel.nameFieldStringValue = "test.md"
        savePanel.beginSheetModal(for: panel) { _ in }
        try? await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertNotNil(panel.attachedSheet, "NSSavePanel must attach as a sheet to the floating preview panel")
        if let sheet = panel.attachedSheet {
            XCTAssertGreaterThanOrEqual(
                sheet.level.rawValue,
                panel.level.rawValue,
                "Save sheet window level (\(sheet.level.rawValue)) must never be below floating preview panel (\(panel.level.rawValue))"
            )
            panel.endSheet(sheet, returnCode: .cancel)
        }
    }

    private func makeHostPanel(session: PreviewSession) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 80, y: 80, width: 820, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentView = NSHostingView(
            rootView: UnifiedPreviewView(session: session, onClose: {}, onTogglePin: {})
                .preferredColorScheme(.dark)
        )
        panel.orderFrontRegardless()
        return panel
    }

    private func waitUntil(timeoutSec: Double = 3.0, condition: @escaping @MainActor () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        let finalValue = await condition()
        XCTAssertTrue(finalValue, "Timed out waiting for rich preview condition")
    }
}
#endif

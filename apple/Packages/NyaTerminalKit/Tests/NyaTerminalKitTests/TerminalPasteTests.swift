import CoreGraphics
import Foundation
import GhosttyTerminal
import ImageIO
import NyaCore
@testable import NyaFilesUI
@testable import NyaTerminalUI
import os
import UniformTypeIdentifiers
import XCTest

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Test Image Generators

private func makeSolidImageData(
    width: Int,
    height: Int,
    r: CGFloat,
    g: CGFloat,
    b: CGFloat,
    type: UTType
) -> Data? {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    ctx.setFillColor(red: r, green: g, blue: b, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let cgImage = ctx.makeImage() else { return nil }

    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else {
        return nil
    }
    CGImageDestinationAddImage(dest, cgImage, nil)
    guard CGImageDestinationFinalize(dest), out.length > 0 else { return nil }
    return out as Data
}

private func isValidPNG(_ data: Data) -> Bool {
    let sig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    return data.count >= 8 && Array(data.prefix(8)) == sig
}

private func isValidJPEG(_ data: Data) -> Bool {
    data.count >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF
}

// MARK: - Terminal & Multi-File Clipboard Paste Tests (macOS + iOS)

@MainActor
final class TerminalPasteTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("nt-paste-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        super.tearDown()
    }

    private func makeServices() -> (MockFileBackend, FileClipboardService, FileTransferService) {
        let backend = MockFileBackend()
        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache")))
        let clipboard = FileClipboardService(materializer: mat)
        let transfer = FileTransferService(backend: backend, materializer: mat)
        return (backend, clipboard, transfer)
    }

    // MARK: - 1. Ghostty Bracketed Paste Framing (Single & Multiple Remote Paths)

    /// Verifies that pasting single AND multiple shell-quoted file/image paths through Ghostty's
    /// text path (`surfaceView.paste(text:)`) wraps them in bracketed-paste markers (`ESC[200~ ... ESC[201~`)
    /// whenever DECSET `?2004` is enabled, and leaves them unbracketed when `?2004` is off.
    func testGhosttySurfacePasteWrapsImagePathInBracketedPasteWhenMode2004Enabled() throws {
        let writtenBox = OSAllocatedUnfairLock<[Data]>(initialState: [])
        let memSession = InMemoryTerminalSession(
            write: { data in
                guard TerminalInputClassifier.isGenuineUserInput(data) else { return }
                writtenBox.withLock { $0.append(data) }
            },
            resize: { _ in },
            suppressesPixelOnlyResizes: true
        )

        let controller = SharedGhosttyController.shared.controller
        #if canImport(AppKit)
        let view = NyaMacTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        view.controller = controller
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(memSession))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        #elseif canImport(UIKit)
        let view = NyaIOSTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        view.controller = controller
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(memSession))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let vc = UIViewController()
        vc.view.addSubview(view)
        window.rootViewController = vc
        window.makeKeyAndVisible()
        vc.view.layoutIfNeeded()
        #endif

        // Wait briefly for Ghostty's surface to materialize.
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            if view.paste(text: "") { break }
        }

        let multiPaths = [
            "/tmp/nyaterminal-drops/IMG_0001.jpg",
            "/tmp/nyaterminal-drops/My Screenshot 2.png",
            "/tmp/nyaterminal-drops/report 'final'.pdf",
        ]
        let escapedMulti = multiPaths.map(shellQuotePath).joined(separator: " ")

        // 1. Enable DECSET ?2004 (Bracketed Paste Mode), just like Claude Code / Codex / zsh.
        memSession.receive(Data("\u{1B}[?2004h".utf8))
        memSession.waitForPendingOutput()
        writtenBox.withLock { $0.removeAll() }

        XCTAssertTrue(view.paste(text: escapedMulti), "Ghostty surface should accept multi-path paste(text:)")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let bracketedBytes = writtenBox.withLock { $0.reduce(Data(), +) }
        let bracketedString = String(decoding: bracketedBytes, as: UTF8.self)
        XCTAssertEqual(
            bracketedString,
            "\u{1B}[200~\(escapedMulti)\u{1B}[201~",
            "When DECSET ?2004 is enabled, pasted multi-file paths must be framed with ESC[200~ ... ESC[201~"
        )
        XCTAssertTrue(
            TerminalInputClassifier.isGenuineUserInput(bracketedBytes),
            "Bracketed paste payload must be classified as genuine user input"
        )

        // 2. Disable DECSET ?2004 — paste should send plain unbracketed paths.
        memSession.receive(Data("\u{1B}[?2004l".utf8))
        memSession.waitForPendingOutput()
        writtenBox.withLock { $0.removeAll() }

        XCTAssertTrue(view.paste(text: escapedMulti))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let plainBytes = writtenBox.withLock { $0.reduce(Data(), +) }
        let plainString = String(decoding: plainBytes, as: UTF8.self)
        XCTAssertEqual(
            plainString,
            escapedMulti,
            "When DECSET ?2004 is disabled, pasted multi-file paths should not have bracketed-paste markers"
        )

        #if canImport(AppKit)
        window.orderOut(nil)
        #endif
    }

    // MARK: - 2. Cross-Platform UTI Classification & Filename Resolution Tests

    func testUTIClassificationAcrossAllClipboardScenarios() {
        // Empty pasteboard
        let empty = FileClipboardService.inspectItemTypes([])
        XCTAssertFalse(empty.hasFilesOrImages)
        XCTAssertFalse(empty.shouldInterceptTerminalPaste)
        XCTAssertEqual(empty.itemCount, 0)

        // Plain text
        let plainText = FileClipboardService.inspectItemTypes([[UTType.utf8PlainText.identifier]], hasStrings: true)
        XCTAssertFalse(plainText.hasFilesOrImages)
        XCTAssertFalse(plainText.shouldInterceptTerminalPaste)

        // Web URL + plain text (e.g. Safari Copy Link)
        let webURL = FileClipboardService.inspectItemTypes(
            [[UTType.url.identifier, UTType.utf8PlainText.identifier]],
            hasStrings: true
        )
        XCTAssertFalse(webURL.hasFilesOrImages)
        XCTAssertFalse(webURL.shouldInterceptTerminalPaste)

        // Rich text + web archive + plist bookkeeping (e.g. Notes / Safari selection)
        let richText = FileClipboardService.inspectItemTypes([[
            UTType.utf8PlainText.identifier,
            UTType.rtf.identifier,
            UTType.webArchive.identifier,
            "com.apple.property-list",
        ]], hasStrings: true)
        XCTAssertFalse(richText.hasFilesOrImages)
        XCTAssertFalse(richText.shouldInterceptTerminalPaste)

        // Rich text + preview image -> File Manager / ⇧⌘V can paste image, normal terminal paste pastes text
        let richWithImage = FileClipboardService.inspectItemTypes([[
            UTType.utf8PlainText.identifier,
            UTType.rtf.identifier,
            UTType.png.identifier,
        ]], hasImages: true, hasStrings: true)
        XCTAssertTrue(richWithImage.hasFilesOrImages)
        XCTAssertFalse(richWithImage.shouldInterceptTerminalPaste)
        XCTAssertTrue(richWithImage.isAllImages)
        XCTAssertEqual(richWithImage.itemCount, 1)
        XCTAssertEqual(richWithImage.pasteActionTitle, "Paste Image")

        // Multiple photos copied from iOS Photos
        let multiPhotos = FileClipboardService.inspectItemTypes([
            [UTType.heic.identifier, UTType.jpeg.identifier],
            [UTType.png.identifier],
            [UTType.gif.identifier],
        ], hasImages: true, hasStrings: false)
        XCTAssertTrue(multiPhotos.hasFilesOrImages)
        XCTAssertTrue(multiPhotos.shouldInterceptTerminalPaste)
        XCTAssertTrue(multiPhotos.isAllImages)
        XCTAssertEqual(multiPhotos.itemCount, 3)
        XCTAssertEqual(multiPhotos.pasteActionTitle, "Paste 3 Images")

        // Multiple files from Files app (even with accompanying filename plain text!)
        let multiFileURLs = FileClipboardService.inspectItemTypes([
            [UTType.fileURL.identifier, UTType.utf8PlainText.identifier],
            [UTType.fileURL.identifier, UTType.pdf.identifier, UTType.utf8PlainText.identifier],
            [UTType.fileURL.identifier, UTType.png.identifier],
        ], hasImages: true, hasStrings: true)
        XCTAssertTrue(multiFileURLs.hasFilesOrImages)
        XCTAssertTrue(multiFileURLs.shouldInterceptTerminalPaste)
        XCTAssertFalse(multiFileURLs.isAllImages)
        XCTAssertEqual(multiFileURLs.itemCount, 3)
        XCTAssertEqual(multiFileURLs.pasteActionTitle, "Paste 3 Files")

        // Mixed Photos + Video
        let photoAndVideo = FileClipboardService.inspectItemTypes([
            [UTType.jpeg.identifier],
            [UTType.quickTimeMovie.identifier],
        ], hasImages: true, hasStrings: false)
        XCTAssertTrue(photoAndVideo.hasFilesOrImages)
        XCTAssertTrue(photoAndVideo.shouldInterceptTerminalPaste)
        XCTAssertFalse(photoAndVideo.isAllImages)
        XCTAssertEqual(photoAndVideo.itemCount, 2)
        XCTAssertEqual(photoAndVideo.pasteActionTitle, "Paste 2 Files")

        // Concrete non-text files without `public.file-url` (e.g. PDF, ZIP, Swift, Folder)
        let concreteFiles = FileClipboardService.inspectItemTypes([
            [UTType.pdf.identifier],
            [UTType.zip.identifier],
            [UTType.swiftSource.identifier],
            [UTType.folder.identifier],
        ])
        XCTAssertTrue(concreteFiles.hasFilesOrImages)
        XCTAssertTrue(concreteFiles.shouldInterceptTerminalPaste)
        XCTAssertFalse(concreteFiles.isAllImages)
        XCTAssertEqual(concreteFiles.itemCount, 4)
    }

    func testFilenameResolutionAndSanitization() {
        XCTAssertEqual(
            FileClipboardService.resolvedFileName(
                suggestedName: "IMG_1234",
                preferredExtension: "jpg",
                isImage: true,
                forceExtension: "jpg"
            ),
            "IMG_1234.jpg"
        )
        XCTAssertEqual(
            FileClipboardService.resolvedFileName(
                suggestedName: "IMG_1234.HEIC",
                preferredExtension: "png",
                isImage: true,
                forceExtension: "png"
            ),
            "IMG_1234.png"
        )
        XCTAssertEqual(
            FileClipboardService.resolvedFileName(
                suggestedName: "dir/sub\nfile",
                preferredExtension: "pdf",
                isImage: false
            ),
            "dir_sub_file.pdf"
        )
        let indexed1 = FileClipboardService.timestampedImageName(fileExtension: "jpg", index: 1)
        let indexed2 = FileClipboardService.timestampedImageName(fileExtension: "jpg", index: 2)
        XCTAssertTrue(indexed1.hasSuffix(".jpg"))
        XCTAssertTrue(indexed1.contains("-01-"))
        XCTAssertTrue(indexed2.contains("-02-"))
        XCTAssertNotEqual(indexed1, indexed2)
    }

    // MARK: - 3. Multi-Item Transfer & Automatic Staging Cleanup (Cross-Platform)

    func testMultiImageDataAndMixedPayloadTransferWithStagingCleanup() async throws {
        let (backend, _, transfer) = makeServices()

        let stagingDir = tempRoot.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let localPDF = stagingDir.appendingPathComponent("spec.pdf")
        try Data("%PDF-1.7 test".utf8).write(to: localPDF)

        let png1 = try XCTUnwrap(makeSolidImageData(width: 10, height: 10, r: 1, g: 0, b: 0, type: .png))
        let jpg2 = try XCTUnwrap(makeSolidImageData(width: 12, height: 8, r: 0, g: 1, b: 0, type: .jpeg))

        // Duplicate remote ref already on target host (zero transfer)
        backend.putFile(nodeId: "host-a", path: "/srv/existing.txt", data: Data("already here".utf8))
        let existingRef = FileTransferRef(nodeId: "host-a", path: "/srv/existing.txt", name: "existing.txt", isDirectory: false)

        let combined = try XCTUnwrap(ClipboardFilePayload.combining([
            .localURLs([localPDF], cleanupDirectories: [stagingDir]),
            .dataItems([
                ClipboardDataItem(data: png1, fileName: "shot.png", isImage: true),
                ClipboardDataItem(data: jpg2, fileName: "shot.png", isImage: true), // intentional name collision
            ]),
            .nyaFiles([existingRef]),
        ]))
        XCTAssertEqual(combined.itemCount, 4)
        XCTAssertFalse(combined.isAllImages)

        let paths = try await transfer.ingestForTerminal(payload: combined, targetNodeId: "host-a")
        XCTAssertEqual(paths.count, 4)
        XCTAssertEqual(paths[0], "/tmp/nyaterminal-drops/spec.pdf")
        XCTAssertEqual(paths[1], "/tmp/nyaterminal-drops/shot.png")
        XCTAssertEqual(paths[2], "/tmp/nyaterminal-drops/shot (1).png")
        XCTAssertEqual(paths[3], "/srv/existing.txt")

        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: "/tmp/nyaterminal-drops/spec.pdf"), Data("%PDF-1.7 test".utf8))
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: "/tmp/nyaterminal-drops/shot.png"), png1)
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: "/tmp/nyaterminal-drops/shot (1).png"), jpg2)
        XCTAssertEqual(backend.uploadCalls, 3, "Same-host ref must not be re-uploaded")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path), "Staging directory must be cleaned up automatically")
    }

    // MARK: - 4. macOS Multi-File / Multi-Image / Mixed Pasteboard Tests

    #if canImport(AppKit)
    func testMacFinderMultiFileAndFolderCopyWithFilenameStrings() async throws {
        let (backend, clipboard, transfer) = makeServices()
        let pb = NSPasteboard(name: .init("moe.lyn.nyaterminal.mac.multifile.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }

        let file1 = tempRoot.appendingPathComponent("alpha.txt")
        let file2 = tempRoot.appendingPathComponent("My Photo (1).png")
        let folder = tempRoot.appendingPathComponent("Docs", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let nested = folder.appendingPathComponent("guide.md")

        let pngBytes = try XCTUnwrap(makeSolidImageData(width: 8, height: 8, r: 0.1, g: 0.4, b: 0.9, type: .png))
        try Data("alpha body".utf8).write(to: file1)
        try pngBytes.write(to: file2)
        try Data("# Guide".utf8).write(to: nested)

        // Mimic macOS Finder copying multiple files + folder: writes both `.fileURL` AND `.string` filenames!
        let item1 = NSPasteboardItem()
        item1.setString(file1.absoluteString, forType: .fileURL)
        item1.setString("alpha.txt\nMy Photo (1).png\nDocs", forType: .string)
        let item2 = NSPasteboardItem()
        item2.setString(file2.absoluteString, forType: .fileURL)
        let item3 = NSPasteboardItem()
        item3.setString(folder.absoluteString, forType: .fileURL)

        pb.clearContents()
        pb.writeObjects([item1, item2, item3])

        XCTAssertTrue(clipboard.hasPasteableFileOrImage(in: pb))

        // Smart ⌘V (`allowImageWhenPlainTextPresent: false`) MUST STILL read all 3 Finder file URLs!
        let payload = try XCTUnwrap(clipboard.readPayload(from: pb, allowImageWhenPlainTextPresent: false))
        XCTAssertEqual(payload.itemCount, 3)

        let remotePaths = try await transfer.ingestForTerminal(payload: payload, targetNodeId: "host-a")
        XCTAssertEqual(remotePaths, [
            "/tmp/nyaterminal-drops/alpha.txt",
            "/tmp/nyaterminal-drops/My Photo (1).png",
            "/tmp/nyaterminal-drops/Docs",
        ])
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: "/tmp/nyaterminal-drops/alpha.txt"), Data("alpha body".utf8))
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: "/tmp/nyaterminal-drops/My Photo (1).png"), pngBytes)
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: "/tmp/nyaterminal-drops/Docs/guide.md"), Data("# Guide".utf8))

        let quoted = remotePaths.map(shellQuotePath).joined(separator: " ")
        XCTAssertEqual(quoted, "/tmp/nyaterminal-drops/alpha.txt '/tmp/nyaterminal-drops/My Photo (1).png' /tmp/nyaterminal-drops/Docs")
    }

    func testMacMultiRawImagePasteboardPNGJPEGAndTIFF() async throws {
        let (backend, clipboard, transfer) = makeServices()
        let pb = NSPasteboard(name: .init("moe.lyn.nyaterminal.mac.multiimg.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }

        let png = try XCTUnwrap(makeSolidImageData(width: 10, height: 10, r: 1, g: 0, b: 0, type: .png))
        let jpeg = try XCTUnwrap(makeSolidImageData(width: 12, height: 12, r: 0, g: 1, b: 0, type: .jpeg))
        let tiff = try XCTUnwrap(makeSolidImageData(width: 14, height: 14, r: 0, g: 0, b: 1, type: .tiff))

        let item1 = NSPasteboardItem()
        item1.setData(png, forType: .png)
        let item2 = NSPasteboardItem()
        item2.setData(jpeg, forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier))
        let item3 = NSPasteboardItem()
        item3.setData(tiff, forType: .tiff)

        pb.clearContents()
        pb.writeObjects([item1, item2, item3])

        XCTAssertTrue(clipboard.hasPasteableFileOrImage(in: pb))

        let payload = try XCTUnwrap(clipboard.readPayload(from: pb, allowImageWhenPlainTextPresent: false))
        guard case .dataItems(let items) = payload else {
            return XCTFail("Expected .dataItems for 3 raw images, got \(payload)")
        }
        XCTAssertEqual(items.count, 3)
        XCTAssertTrue(payload.isAllImages)

        // Item 0: exact PNG bytes
        XCTAssertEqual(items[0].data, png)
        XCTAssertTrue(items[0].fileName.hasSuffix(".png"))
        // Item 1: exact passthrough JPEG bytes
        XCTAssertEqual(items[1].data, jpeg)
        XCTAssertTrue(items[1].fileName.hasSuffix(".jpg"))
        // Item 2: TIFF transcoded cleanly to PNG
        XCTAssertTrue(isValidPNG(items[2].data))
        XCTAssertTrue(items[2].fileName.hasSuffix(".png"))

        let remotePaths = try await transfer.ingestForTerminal(payload: payload, targetNodeId: "host-a")
        XCTAssertEqual(remotePaths.count, 3)
        XCTAssertEqual(backend.uploadCalls, 3)
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: remotePaths[0]), png)
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: remotePaths[1]), jpeg)
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: remotePaths[2]), items[2].data)
    }

    func testMacHEICAndGIFPasteboardSupport() throws {
        let (_, clipboard, _) = makeServices()
        let pb = NSPasteboard(name: .init("moe.lyn.nyaterminal.mac.heicgif.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }

        let gif = try XCTUnwrap(makeSolidImageData(width: 6, height: 6, r: 0.8, g: 0.2, b: 0.5, type: .gif))
        let heic = makeSolidImageData(width: 8, height: 8, r: 0.3, g: 0.7, b: 0.2, type: .heic)

        var pbItems: [NSPasteboardItem] = []
        let gifItem = NSPasteboardItem()
        gifItem.setData(gif, forType: NSPasteboard.PasteboardType(UTType.gif.identifier))
        pbItems.append(gifItem)

        if let heic {
            let heicItem = NSPasteboardItem()
            heicItem.setData(heic, forType: NSPasteboard.PasteboardType(UTType.heic.identifier))
            pbItems.append(heicItem)
        }

        pb.clearContents()
        pb.writeObjects(pbItems)

        XCTAssertTrue(clipboard.hasPasteableFileOrImage(in: pb))
        let payload = try XCTUnwrap(clipboard.readPayload(from: pb, allowImageWhenPlainTextPresent: false))
        guard case .dataItems(let items) = payload else {
            return XCTFail("Expected .dataItems")
        }
        XCTAssertEqual(items.count, pbItems.count)
        XCTAssertEqual(items[0].data, gif)
        XCTAssertTrue(items[0].fileName.hasSuffix(".gif"))
        if heic != nil {
            XCTAssertTrue(isValidPNG(items[1].data), "HEIC should transcode cleanly to PNG")
            XCTAssertTrue(items[1].fileName.hasSuffix(".png"))
        }
    }

    func testMacMixedFileURLAndRawImagePreservesOrder() async throws {
        let (backend, clipboard, transfer) = makeServices()
        let pb = NSPasteboard(name: .init("moe.lyn.nyaterminal.mac.mixed.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }

        let pdfFile = tempRoot.appendingPathComponent("first.pdf")
        let txtFile = tempRoot.appendingPathComponent("third.txt")
        try Data("%PDF-1".utf8).write(to: pdfFile)
        try Data("third".utf8).write(to: txtFile)
        let midPNG = try XCTUnwrap(makeSolidImageData(width: 8, height: 8, r: 0.5, g: 0.5, b: 0.5, type: .png))

        let i0 = NSPasteboardItem()
        i0.setString(pdfFile.absoluteString, forType: .fileURL)
        let i1 = NSPasteboardItem()
        i1.setData(midPNG, forType: .png)
        let i2 = NSPasteboardItem()
        i2.setString(txtFile.absoluteString, forType: .fileURL)

        pb.clearContents()
        pb.writeObjects([i0, i1, i2])

        let payload = try XCTUnwrap(clipboard.readPayload(from: pb, allowImageWhenPlainTextPresent: true))
        XCTAssertEqual(payload.itemCount, 3)

        let remotePaths = try await transfer.ingestForTerminal(payload: payload, targetNodeId: "host-a")
        XCTAssertEqual(remotePaths.count, 3)
        XCTAssertTrue(remotePaths[0].hasSuffix("/first.pdf"))
        XCTAssertTrue(remotePaths[1].hasSuffix(".png"))
        XCTAssertTrue(remotePaths[2].hasSuffix("/third.txt"))
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: remotePaths[1]), midPNG)
    }

    func testMacPlainTextOnlyReturnsNil() {
        let (_, clipboard, _) = makeServices()
        let pb = NSPasteboard(name: .init("moe.lyn.nyaterminal.mac.text.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }

        pb.clearContents()
        pb.setString("echo hello world", forType: .string)

        XCTAssertFalse(clipboard.hasPasteableFileOrImage(in: pb))
        XCTAssertNil(clipboard.readPayload(from: pb, allowImageWhenPlainTextPresent: false))
        XCTAssertNil(clipboard.readPayload(from: pb, allowImageWhenPlainTextPresent: true))
    }

    func testMacFilePromiseMultiItemDragAndDropAndFileBrowserPaste() async throws {
        let (backend, clipboard, transfer) = makeServices()
        backend.putDirectory(nodeId: "host-a", path: "/uploads")

        // 1. Test AppKit NSFilePromiseProvider detection on NSPasteboard (like macOS Photos.app drag)
        final class TestPromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
            let queue = OperationQueue()
            func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
                "IMG.jpg"
            }
            func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { queue }
            func filePromiseProvider(
                _ filePromiseProvider: NSFilePromiseProvider,
                writePromiseTo url: URL,
                completionHandler: @escaping (Error?) -> Void
            ) {
                completionHandler(nil)
            }
        }

        let jpg1 = try XCTUnwrap(makeSolidImageData(width: 8, height: 8, r: 1, g: 0.3, b: 0.1, type: .jpeg))
        let jpg2 = try XCTUnwrap(makeSolidImageData(width: 10, height: 10, r: 0.1, g: 0.3, b: 1, type: .jpeg))
        let delegate = TestPromiseDelegate()
        let prov0 = NSFilePromiseProvider(fileType: UTType.jpeg.identifier, delegate: delegate)
        let prov1 = NSFilePromiseProvider(fileType: UTType.jpeg.identifier, delegate: delegate)

        let dragPB = NSPasteboard(name: .init("moe.lyn.nyaterminal.mac.promise.\(UUID().uuidString)"))
        defer { dragPB.releaseGlobally() }
        dragPB.clearContents()
        dragPB.writeObjects([prov0, prov1])

        XCTAssertTrue(clipboard.hasPasteableFileOrImage(in: dragPB))
        XCTAssertNil(clipboard.readPayload(from: dragPB, allowImageWhenPlainTextPresent: true))
        let detectedReceivers = clipboard.readFilePromises(from: dragPB)
        XCTAssertEqual(detectedReceivers.count, 2)

        // 2. Test receiveFilePromises ordering, out-of-order concurrent delivery, remote upload & staging cleanup
        final class MockPromiseReceiver: NSFilePromiseReceiver, @unchecked Sendable {
            let fileName: String
            let payload: Data
            let delayMs: UInt32
            init(fileName: String, payload: Data, delayMs: UInt32) {
                self.fileName = fileName
                self.payload = payload
                self.delayMs = delayMs
                super.init()
            }
            @available(*, unavailable)
            required init?(pasteboardPropertyList propertyList: Any, ofType type: NSPasteboard.PasteboardType) {
                fatalError("not used")
            }
            override var fileNames: [String] { [fileName] }
            override func receivePromisedFiles(
                atDestination destinationDir: URL,
                options: [AnyHashable: Any] = [:],
                operationQueue: OperationQueue,
                reader: @escaping (URL, (any Error)?) -> Void
            ) {
                let name = fileName
                let data = payload
                let delay = delayMs
                operationQueue.addOperation {
                    if delay > 0 { usleep(delay * 1000) }
                    let dest = destinationDir.appendingPathComponent(name)
                    do {
                        try data.write(to: dest)
                        reader(dest, nil)
                    } catch {
                        reader(dest, error)
                    }
                }
            }
        }

        // Receiver 0 finishes AFTER receiver 1 — receiveFilePromises must still preserve original order!
        let mockReceivers: [NSFilePromiseReceiver] = [
            MockPromiseReceiver(fileName: "IMG_1001.jpg", payload: jpg1, delayMs: 40),
            MockPromiseReceiver(fileName: "IMG_1002.jpg", payload: jpg2, delayMs: 5),
        ]
        let rawPromisePayload = await clipboard.receiveFilePromises(mockReceivers)
        let promisePayload = try XCTUnwrap(rawPromisePayload)
        var stagingDirs: [URL] = []
        if case .localURLs(_, let dirs) = promisePayload {
            stagingDirs = dirs
        }
        let paths = try await transfer.ingestForTerminal(payload: promisePayload, targetNodeId: "host-a")
        XCTAssertEqual(paths, [
            "/tmp/nyaterminal-drops/IMG_1001.jpg",
            "/tmp/nyaterminal-drops/IMG_1002.jpg",
        ])
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: paths[0]), jpg1)
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: paths[1]), jpg2)
        for dir in stagingDirs {
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        }

        // 2. Test FileBrowserModel multi-image paste into remote directory on macOS
        let mat = clipboard.materializer
        let model = FileBrowserModel(
            backend: backend,
            materializer: mat,
            transferService: transfer,
            clipboardService: clipboard,
            preferences: AppPreferences(),
            transfers: TransferQueue(),
            nodeId: "host-a",
            initialPath: "/uploads"
        )
        model.load(path: "/uploads", recordHistory: false)
        try await waitUntil { !model.loading }

        let imgPB = NSPasteboard(name: .init("moe.lyn.nyaterminal.mac.fbpaste.\(UUID().uuidString)"))
        defer { imgPB.releaseGlobally() }
        let i0 = NSPasteboardItem()
        i0.setData(jpg1, forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier))
        let i1 = NSPasteboardItem()
        i1.setData(jpg2, forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier))
        imgPB.clearContents()
        imgPB.writeObjects([i0, i1])

        XCTAssertTrue(model.canPasteFromClipboard(from: imgPB))
        model.pasteFromClipboard(from: imgPB)
        try await waitUntil { model.busyMessage == nil && backend.allFilePaths(nodeId: "host-a").filter { $0.hasPrefix("/uploads/") }.count == 2 }
        XCTAssertEqual(model.toastMessage, "Pasted 2 items")
    }
    #endif

    // MARK: - 5. iOS Multi-Photo / Multi-File / Compose Bar / Terminal Paste Tests

    #if canImport(UIKit)
    func testIOSPhotosMultiImageCopyUploadsAllImagesInOrder() async throws {
        let (backend, clipboard, transfer) = makeServices()
        let pb = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pb.name) }

        let png1 = try XCTUnwrap(makeSolidImageData(width: 10, height: 10, r: 1, g: 0, b: 0, type: .png))
        let png2 = try XCTUnwrap(makeSolidImageData(width: 16, height: 12, r: 0, g: 1, b: 0, type: .png))
        let png3 = try XCTUnwrap(makeSolidImageData(width: 20, height: 14, r: 0, g: 0, b: 1, type: .png))
        let img1 = try XCTUnwrap(UIImage(data: png1))
        let img2 = try XCTUnwrap(UIImage(data: png2))
        let img3 = try XCTUnwrap(UIImage(data: png3))

        // Mimic iOS Photos multi-select Copy -> puts all 3 images on pasteboard
        pb.images = [img1, img2, img3]

        let inspection = clipboard.inspect(pasteboard: pb)
        XCTAssertTrue(inspection.hasFilesOrImages)
        XCTAssertTrue(inspection.shouldInterceptTerminalPaste)
        XCTAssertTrue(inspection.isAllImages)
        XCTAssertEqual(inspection.itemCount, 3)
        XCTAssertEqual(inspection.pasteActionTitle, "Paste 3 Images")

        // Async NSItemProvider path (used by terminal, compose bar, and file browser)
        let rawPayload = await clipboard.readPayloadAsync(from: pb, allowImageWhenPlainTextPresent: false)
        let payload = try XCTUnwrap(rawPayload)
        XCTAssertEqual(payload.itemCount, 3)
        XCTAssertTrue(payload.isAllImages)

        let remotePaths = try await transfer.ingestForTerminal(payload: payload, targetNodeId: "host-a")
        XCTAssertEqual(remotePaths.count, 3, "All 3 copied photos must be uploaded, NOT just the first one!")
        XCTAssertEqual(Set(remotePaths).count, 3, "Every uploaded photo must have a distinct remote path")
        XCTAssertEqual(backend.uploadCalls, 3)
        for path in remotePaths {
            let uploaded = try XCTUnwrap(backend.fileData(nodeId: "host-a", path: path))
            XCTAssertFalse(uploaded.isEmpty)
        }

        // Synchronous fallback must ALSO read all 3 images
        let syncPayload = try XCTUnwrap(clipboard.readPayload(from: pb, allowImageWhenPlainTextPresent: false))
        XCTAssertEqual(syncPayload.itemCount, 3)
    }

    func testIOSPhotosMultiProviderPreservesSuggestedNamesAndFormats() async throws {
        let (backend, clipboard, transfer) = makeServices()
        let pb = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pb.name) }

        let jpeg = try XCTUnwrap(makeSolidImageData(width: 12, height: 10, r: 0.9, g: 0.2, b: 0.1, type: .jpeg))
        let png = try XCTUnwrap(makeSolidImageData(width: 14, height: 10, r: 0.1, g: 0.8, b: 0.2, type: .png))
        let gif = try XCTUnwrap(makeSolidImageData(width: 8, height: 8, r: 0.2, g: 0.3, b: 0.9, type: .gif))
        let heic = makeSolidImageData(width: 10, height: 10, r: 0.7, g: 0.6, b: 0.1, type: .heic)

        // Provider 0: Photos HEIC+JPEG asset -> prefers passthrough JPEG, keeps IMG_0001.jpg
        let p0 = NSItemProvider()
        p0.suggestedName = "IMG_0001"
        if let heic {
            p0.registerDataRepresentation(forTypeIdentifier: UTType.heic.identifier, visibility: .all) { handler in
                handler(heic, nil)
                return nil
            }
        }
        p0.registerDataRepresentation(forTypeIdentifier: UTType.jpeg.identifier, visibility: .all) { handler in
            handler(jpeg, nil)
            return nil
        }

        // Provider 1: PNG screenshot with space in name
        let p1 = NSItemProvider()
        p1.suggestedName = "My Screenshot 2"
        p1.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { handler in
            handler(png, nil)
            return nil
        }

        // Provider 2: GIF
        let p2 = NSItemProvider()
        p2.suggestedName = "demo"
        p2.registerDataRepresentation(forTypeIdentifier: UTType.gif.identifier, visibility: .all) { handler in
            handler(gif, nil)
            return nil
        }

        var providers = [p0, p1, p2]

        // Provider 3: HEIC-only photo -> transcoded to PNG with `.png` extension!
        if let heic {
            let p3 = NSItemProvider()
            p3.suggestedName = "IMG_0004.HEIC"
            p3.registerDataRepresentation(forTypeIdentifier: UTType.heic.identifier, visibility: .all) { handler in
                handler(heic, nil)
                return nil
            }
            providers.append(p3)
        }

        pb.itemProviders = providers

        let rawPayload = await clipboard.readPayloadAsync(from: pb, allowImageWhenPlainTextPresent: false)
        let payload = try XCTUnwrap(rawPayload)
        guard case .dataItems(let items) = payload else {
            return XCTFail("Expected .dataItems, got \(payload)")
        }
        XCTAssertEqual(items.count, providers.count)
        XCTAssertEqual(items[0].fileName, "IMG_0001.jpg")
        XCTAssertEqual(items[0].data, jpeg)
        XCTAssertTrue(isValidJPEG(items[0].data))

        XCTAssertEqual(items[1].fileName, "My Screenshot 2.png")
        XCTAssertEqual(items[1].data, png)

        XCTAssertEqual(items[2].fileName, "demo.gif")
        XCTAssertEqual(items[2].data, gif)

        if heic != nil {
            XCTAssertEqual(items[3].fileName, "IMG_0004.png")
            XCTAssertTrue(isValidPNG(items[3].data))
        }

        let remotePaths = try await transfer.ingestForTerminal(payload: payload, targetNodeId: "host-a")
        XCTAssertEqual(remotePaths[0], "/tmp/nyaterminal-drops/IMG_0001.jpg")
        XCTAssertEqual(remotePaths[1], "/tmp/nyaterminal-drops/My Screenshot 2.png")
        XCTAssertEqual(remotePaths[2], "/tmp/nyaterminal-drops/demo.gif")
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: remotePaths[0]), jpeg)
    }

    func testIOSFilesAppMultiFileProvidersAndMixedMedia() async throws {
        let (backend, clipboard, transfer) = makeServices()
        let pb = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pb.name) }

        let pdfURL = tempRoot.appendingPathComponent("design spec.pdf")
        let zipURL = tempRoot.appendingPathComponent("assets.zip")
        let jsonURL = tempRoot.appendingPathComponent("config.json")
        let mp4URL = tempRoot.appendingPathComponent("clip.mp4")

        try Data("%PDF-1.7 design".utf8).write(to: pdfURL)
        try Data([0x50, 0x4B, 0x03, 0x04, 0x01, 0x02]).write(to: zipURL)
        try Data("{\"ok\":true}".utf8).write(to: jsonURL)
        try Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70]).write(to: mp4URL)

        let p0 = try XCTUnwrap(NSItemProvider(contentsOf: pdfURL))
        p0.suggestedName = "design spec"
        let p1 = try XCTUnwrap(NSItemProvider(contentsOf: zipURL))
        p1.suggestedName = "assets"
        let p2 = try XCTUnwrap(NSItemProvider(contentsOf: jsonURL))
        p2.suggestedName = "config"
        let p3 = try XCTUnwrap(NSItemProvider(contentsOf: mp4URL))
        p3.suggestedName = "clip"
        pb.itemProviders = [p0, p1, p2, p3]

        let inspection = clipboard.inspect(pasteboard: pb)
        XCTAssertTrue(inspection.hasFilesOrImages)
        XCTAssertTrue(inspection.shouldInterceptTerminalPaste)
        XCTAssertFalse(inspection.isAllImages)
        XCTAssertEqual(inspection.itemCount, 4)
        XCTAssertEqual(inspection.pasteActionTitle, "Paste 4 Files")

        let rawPayload = await clipboard.readPayloadAsync(from: pb, allowImageWhenPlainTextPresent: false)
        let payload = try XCTUnwrap(rawPayload)
        XCTAssertEqual(payload.itemCount, 4)

        var stagingDirs: [URL] = []
        if case .localURLs(_, let dirs) = payload {
            stagingDirs = dirs
        }

        let remotePaths = try await transfer.ingestForTerminal(payload: payload, targetNodeId: "host-a")
        XCTAssertEqual(remotePaths, [
            "/tmp/nyaterminal-drops/design spec.pdf",
            "/tmp/nyaterminal-drops/assets.zip",
            "/tmp/nyaterminal-drops/config.json",
            "/tmp/nyaterminal-drops/clip.mp4",
        ])
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: "/tmp/nyaterminal-drops/design spec.pdf"), Data("%PDF-1.7 design".utf8))
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: "/tmp/nyaterminal-drops/assets.zip"), Data([0x50, 0x4B, 0x03, 0x04, 0x01, 0x02]))
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: "/tmp/nyaterminal-drops/config.json"), Data("{\"ok\":true}".utf8))
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: "/tmp/nyaterminal-drops/clip.mp4"), Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70]))

        for dir in stagingDirs {
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path), "iOS temp staging dir must be cleaned up")
        }
    }

    func testIOSFileURLItemsWithAccompanyingFilenamePlainTextUploadActualFiles() async throws {
        let (backend, clipboard, transfer) = makeServices()
        let pb = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pb.name) }

        let txt1 = tempRoot.appendingPathComponent("notes.txt")
        let md2 = tempRoot.appendingPathComponent("README.md")
        try Data("ACTUAL NOTES CONTENT".utf8).write(to: txt1)
        try Data("# REAL README".utf8).write(to: md2)

        // Mimic copying text files with `public.file-url` + accompanying filename string
        pb.setItems([
            [
                UTType.fileURL.identifier: txt1.dataRepresentation,
                UTType.utf8PlainText.identifier: "notes.txt",
            ],
            [
                UTType.fileURL.identifier: md2.dataRepresentation,
                UTType.utf8PlainText.identifier: "README.md",
            ],
        ])

        let inspection = clipboard.inspect(pasteboard: pb)
        XCTAssertTrue(inspection.shouldInterceptTerminalPaste)
        XCTAssertEqual(inspection.itemCount, 2)

        let rawPayload = await clipboard.readPayloadAsync(from: pb, allowImageWhenPlainTextPresent: false)
        let payload = try XCTUnwrap(rawPayload)
        let remotePaths = try await transfer.ingestForTerminal(payload: payload, targetNodeId: "host-a")
        XCTAssertEqual(remotePaths, [
            "/tmp/nyaterminal-drops/notes.txt",
            "/tmp/nyaterminal-drops/README.md",
        ])
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: "/tmp/nyaterminal-drops/notes.txt"), Data("ACTUAL NOTES CONTENT".utf8))
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: "/tmp/nyaterminal-drops/README.md"), Data("# REAL README".utf8))
    }

    func testIOSPlainTextWebURLAndRichTextWithPreviewImagePrecedence() async throws {
        let (_, clipboard, _) = makeServices()
        let pb = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pb.name) }

        // 1. Plain text
        pb.string = "git status && ls -la"
        XCTAssertFalse(clipboard.hasPasteableFileOrImage(in: pb, allowImageWhenPlainTextPresent: false))
        let plainRes = await clipboard.readPayloadAsync(from: pb, allowImageWhenPlainTextPresent: false)
        XCTAssertNil(plainRes)

        // 2. Web URL
        pb.setItems([[
            UTType.url.identifier: "https://example.com/docs",
            UTType.utf8PlainText.identifier: "https://example.com/docs",
        ]])
        XCTAssertFalse(clipboard.hasPasteableFileOrImage(in: pb, allowImageWhenPlainTextPresent: false))
        let urlRes = await clipboard.readPayloadAsync(from: pb, allowImageWhenPlainTextPresent: false)
        XCTAssertNil(urlRes)

        // 3. Rich text + preview PNG
        let png = try XCTUnwrap(makeSolidImageData(width: 8, height: 8, r: 0.4, g: 0.4, b: 0.8, type: .png))
        pb.setItems([[
            UTType.utf8PlainText.identifier: "Copied paragraph",
            UTType.png.identifier: png,
        ]])
        XCTAssertFalse(clipboard.hasPasteableFileOrImage(in: pb, allowImageWhenPlainTextPresent: false))
        XCTAssertTrue(clipboard.hasPasteableFileOrImage(in: pb, allowImageWhenPlainTextPresent: true))

        // Normal terminal paste -> nil (delegates to Ghostty text paste)
        let normalRes = await clipboard.readPayloadAsync(from: pb, allowImageWhenPlainTextPresent: false)
        XCTAssertNil(normalRes)

        // File Manager / explicit ⇧⌘V -> extracts the image
        let rawExplicit = await clipboard.readPayloadAsync(from: pb, allowImageWhenPlainTextPresent: true)
        let explicitRes = try XCTUnwrap(rawExplicit)
        XCTAssertEqual(explicitRes.itemCount, 1)
        XCTAssertTrue(explicitRes.isAllImages)
    }

    func testIOSComposeBarSmartPasteAndCaretInsertion() {
        let textView = ComposeUITextView()
        textView.onCanSmartPaste = { true }
        XCTAssertTrue(textView.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil))

        var smartPasteCalled = false
        textView.onSmartPaste = {
            smartPasteCalled = true
            return true
        }
        textView.paste(nil)
        XCTAssertTrue(smartPasteCalled)

        // Empty compose box -> inserts paths cleanly
        textView.text = ""
        textView.selectedRange = NSRange(location: 0, length: 0)
        textView.insertPastedPaths("/tmp/a.png /tmp/b.png")
        XCTAssertEqual(textView.text, "/tmp/a.png /tmp/b.png")

        // Appending after existing prompt without trailing space -> adds leading space
        textView.text = "Compare"
        textView.selectedRange = NSRange(location: 7, length: 0)
        textView.insertPastedPaths("/tmp/a.png /tmp/b.png")
        XCTAssertEqual(textView.text, "Compare /tmp/a.png /tmp/b.png")

        // Inserting in the middle of words -> adds both surrounding spaces cleanly
        textView.text = "Checknow"
        textView.selectedRange = NSRange(location: 5, length: 0)
        textView.insertPastedPaths("/tmp/a.png")
        XCTAssertEqual(textView.text, "Check /tmp/a.png now")
    }

    func testIOSTerminalViewCanPerformActionAndSmartPasteRouting() {
        let view = NyaIOSTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        view.onCanSmartPaste = { true }
        XCTAssertTrue(view.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil))

        var handled = false
        view.onSmartPaste = {
            handled = true
            return true
        }
        view.paste(nil)
        XCTAssertTrue(handled)
    }

    func testIOSFileBrowserModelMultiImageAndMultiFilePaste() async throws {
        let (backend, clipboard, transfer) = makeServices()
        backend.putDirectory(nodeId: "host-a", path: "/ios-uploads")

        let model = FileBrowserModel(
            backend: backend,
            materializer: clipboard.materializer,
            transferService: transfer,
            clipboardService: clipboard,
            preferences: AppPreferences(),
            transfers: TransferQueue(),
            nodeId: "host-a",
            initialPath: "/ios-uploads"
        )
        model.load(path: "/ios-uploads", recordHistory: false)
        try await waitUntil { !model.loading }

        let pb = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pb.name) }

        let png1 = try XCTUnwrap(makeSolidImageData(width: 10, height: 10, r: 1, g: 0, b: 0, type: .png))
        let png2 = try XCTUnwrap(makeSolidImageData(width: 12, height: 12, r: 0, g: 0, b: 1, type: .png))
        let img1 = try XCTUnwrap(UIImage(data: png1))
        let img2 = try XCTUnwrap(UIImage(data: png2))
        pb.images = [img1, img2]

        XCTAssertTrue(model.canPasteFromClipboard(from: pb))
        XCTAssertEqual(model.pasteClipboardActionTitle(from: pb), "Paste 2 Images")

        model.pasteFromClipboard(from: pb)
        try await waitUntil {
            model.busyMessage == nil
                && backend.allFilePaths(nodeId: "host-a").filter { $0.hasPrefix("/ios-uploads/") }.count == 2
        }
        XCTAssertEqual(model.toastMessage, "Pasted 2 items")

        // Also test unnamed NSItemProvider(contentsOf:) files (no suggestedName) preserve extensions & bytes!
        let pdfURL = tempRoot.appendingPathComponent("unnamed-source.pdf")
        try Data("%PDF-unnamed".utf8).write(to: pdfURL)
        let p = try XCTUnwrap(NSItemProvider(contentsOf: pdfURL))
        pb.itemProviders = [p]
        XCTAssertTrue(model.canPasteFromClipboard(from: pb))
        XCTAssertEqual(model.pasteClipboardActionTitle(from: pb), "Paste File")

        model.pasteFromClipboard(from: pb)
        try await waitUntil {
            model.busyMessage == nil
                && backend.allFilePaths(nodeId: "host-a").filter { $0.hasPrefix("/ios-uploads/") && $0.hasSuffix(".pdf") }.count == 1
        }
        let pdfRemote = try XCTUnwrap(backend.allFilePaths(nodeId: "host-a").first { $0.hasPrefix("/ios-uploads/") && $0.hasSuffix(".pdf") })
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: pdfRemote), Data("%PDF-unnamed".utf8))
    }
    #endif

    private func waitUntil(timeoutSec: Double = 3.0, condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(condition(), "Timed out waiting for condition")
    }
}

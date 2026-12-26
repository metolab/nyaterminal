import CoreGraphics
import Foundation
import ImageIO
import NyaCore
@testable import NyaFilesUI
import os
import SwiftUI
import UniformTypeIdentifiers
import XCTest

#if canImport(AppKit)
import AppKit
#endif

// MARK: - Deterministic Multi-Node Mock File Backend

final class MockFileBackend: FileBackendProtocol, @unchecked Sendable {
    struct StoredFile: Sendable {
        var data: Data
        var modifiedUnix: Int64
        var mode: UInt32
    }

    private struct State {
        var files: [String: [String: StoredFile]] = [:] // nodeId -> (path -> StoredFile)
        var dirs: [String: Set<String>] = [:]          // nodeId -> set of directory paths
        var listDirCalls: Int = 0
        var readRangeCalls: Int = 0
        var downloadCalls: Int = 0
        var uploadCalls: Int = 0
        var artificialDownloadDelayMs: UInt32 = 0
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    var listDirCalls: Int { lock.withLock { $0.listDirCalls } }
    var readRangeCalls: Int { lock.withLock { $0.readRangeCalls } }
    var downloadCalls: Int { lock.withLock { $0.downloadCalls } }
    var uploadCalls: Int { lock.withLock { $0.uploadCalls } }

    func setArtificialDownloadDelayMs(_ ms: UInt32) {
        lock.withLock { $0.artificialDownloadDelayMs = ms }
    }

    func putFile(nodeId: String, path: String, data: Data, modifiedUnix: Int64 = 1_700_000_000, mode: UInt32 = 0o100644) {
        let norm = normalize(path)
        lock.withLock { st in
            st.files[nodeId, default: [:]][norm] = StoredFile(data: data, modifiedUnix: modifiedUnix, mode: mode)
            var cur = URL(fileURLWithPath: norm).deletingLastPathComponent().path
            while !cur.isEmpty {
                st.dirs[nodeId, default: []].insert(normalize(cur))
                if cur == "/" { break }
                cur = URL(fileURLWithPath: cur).deletingLastPathComponent().path
            }
        }
    }

    func putDirectory(nodeId: String, path: String) {
        let norm = normalize(path)
        lock.withLock { st in
            var cur = norm
            while !cur.isEmpty {
                st.dirs[nodeId, default: []].insert(normalize(cur))
                if cur == "/" { break }
                cur = URL(fileURLWithPath: cur).deletingLastPathComponent().path
            }
        }
    }

    func fileData(nodeId: String, path: String) -> Data? {
        let norm = normalize(path)
        return lock.withLock { $0.files[nodeId]?[norm]?.data }
    }

    func allFilePaths(nodeId: String) -> [String] {
        lock.withLock { Array(($0.files[nodeId] ?? [:]).keys).sorted() }
    }

    // MARK: - FileBackendProtocol

    func listDir(nodeId: String, path: String) async throws -> CoreListDirResult {
        try listDirBlocking(nodeId: nodeId, path: path)
    }

    func listDirBlocking(nodeId: String, path: String) throws -> CoreListDirResult {
        let target = normalize(path == "~" ? "/home/user" : path)
        return lock.withLock { st in
            st.listDirCalls += 1
            let nodeDirs = st.dirs[nodeId] ?? []
            let nodeFiles = st.files[nodeId] ?? [:]
            let exists = nodeDirs.contains(target) || target == "/"

            var entries: [CoreFileEntry] = []
            var seen = Set<String>()

            for d in nodeDirs where d != target {
                let parent = normalize(URL(fileURLWithPath: d).deletingLastPathComponent().path)
                if parent == target, seen.insert(d).inserted {
                    entries.append(CoreFileEntry(
                        name: URL(fileURLWithPath: d).lastPathComponent,
                        path: d,
                        kind: "directory",
                        size: 0,
                        modifiedUnix: 1_700_000_000,
                        mode: 0o040755,
                        symlinkTarget: nil
                    ))
                }
            }

            for (fPath, stored) in nodeFiles {
                let parent = normalize(URL(fileURLWithPath: fPath).deletingLastPathComponent().path)
                if parent == target, seen.insert(fPath).inserted {
                    entries.append(CoreFileEntry(
                        name: URL(fileURLWithPath: fPath).lastPathComponent,
                        path: fPath,
                        kind: "file",
                        size: UInt64(stored.data.count),
                        modifiedUnix: stored.modifiedUnix,
                        mode: stored.mode,
                        symlinkTarget: nil
                    ))
                }
            }

            return CoreListDirResult(
                requestedPath: target,
                resolvedPath: target,
                exists: exists,
                entries: entries,
                truncated: false
            )
        }
    }

    func createDir(nodeId: String, path: String) async throws {
        let norm = normalize(path)
        lock.withLock { st in
            var cur = norm
            while !cur.isEmpty && cur != "/" {
                st.dirs[nodeId, default: []].insert(cur)
                cur = normalize(URL(fileURLWithPath: cur).deletingLastPathComponent().path)
            }
            st.dirs[nodeId, default: []].insert("/")
        }
    }

    func readFileRange(nodeId: String, path: String, offset: UInt64, length: UInt32) async throws -> CoreReadFileResult {
        let norm = normalize(path)
        return try lock.withLock { st in
            st.readRangeCalls += 1
            guard let stored = st.files[nodeId]?[norm] else {
                throw FileInfraError.fileNotFound(norm)
            }
            let total = UInt64(stored.data.count)
            if offset >= total {
                return CoreReadFileResult(path: norm, offset: offset, totalSize: total, data: Data(), eof: true)
            }
            let start = Int(offset)
            let end = min(stored.data.count, start + Int(length))
            let slice = Data(stored.data[start..<end])
            let eof = UInt64(end) >= total
            return CoreReadFileResult(path: norm, offset: offset, totalSize: total, data: slice, eof: eof)
        }
    }

    func uploadFile(nodeId: String, localPath: String, remotePath: String, policy: String) async throws -> CoreUploadResult {
        let data = try Data(contentsOf: URL(fileURLWithPath: localPath))
        let name = URL(fileURLWithPath: localPath).lastPathComponent
        return try await uploadBytes(nodeId: nodeId, data: data, fileName: name, remotePath: remotePath, policy: policy)
    }

    func uploadBytes(nodeId: String, data: Data, fileName: String, remotePath: String, policy: String) async throws -> CoreUploadResult {
        let norm = normalize(remotePath)
        let finalPath: String = lock.withLock { st in
            st.uploadCalls += 1
            var candidate = norm
            if policy == "rename", st.files[nodeId]?[candidate] != nil {
                let url = URL(fileURLWithPath: norm)
                let dir = url.deletingLastPathComponent().path
                let ext = url.pathExtension
                let stem = url.deletingPathExtension().lastPathComponent
                for i in 1..<1000 {
                    let nextName = ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)"
                    let nextPath = FileTransferService.joinPath(dir, nextName)
                    if st.files[nodeId]?[nextPath] == nil {
                        candidate = nextPath
                        break
                    }
                }
            }
            st.files[nodeId, default: [:]][candidate] = StoredFile(
                data: data,
                modifiedUnix: Int64(Date().timeIntervalSince1970),
                mode: 0o100644
            )
            var cur = URL(fileURLWithPath: candidate).deletingLastPathComponent().path
            while !cur.isEmpty {
                st.dirs[nodeId, default: []].insert(normalize(cur))
                if cur == "/" { break }
                cur = URL(fileURLWithPath: cur).deletingLastPathComponent().path
            }
            return candidate
        }
        return CoreUploadResult(finalPath: finalPath, bytesWritten: UInt64(data.count), skipped: false)
    }

    func downloadFile(nodeId: String, remotePath: String, localPath: String, trackTransfer: Bool) async throws -> UInt64 {
        try downloadFileBlocking(nodeId: nodeId, remotePath: remotePath, localPath: localPath, trackTransfer: trackTransfer)
    }

    func downloadFileBlocking(nodeId: String, remotePath: String, localPath: String, trackTransfer: Bool) throws -> UInt64 {
        let norm = normalize(remotePath)
        let delayMs = lock.withLock { $0.artificialDownloadDelayMs }
        if delayMs > 0 {
            usleep(delayMs * 1000)
        }
        let data: Data = try lock.withLock { st in
            st.downloadCalls += 1
            guard let stored = st.files[nodeId]?[norm] else {
                throw FileInfraError.fileNotFound(norm)
            }
            return stored.data
        }
        let dest = URL(fileURLWithPath: localPath)
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: dest, options: .atomic)
        return UInt64(data.count)
    }

    private func normalize(_ raw: String) -> String {
        FileTransferService.normalizePath(raw)
    }
}

// MARK: - Test Helper: Generate Real PNG Bytes with CoreGraphics

private func makeTestPNG(width: Int, height: Int) -> Data {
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
    ctx.setFillColor(red: 0.2, green: 0.6, blue: 0.95, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let cgImage = ctx.makeImage()!

    let mutableData = NSMutableData()
    let dest = CGImageDestinationCreateWithData(mutableData, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cgImage, nil)
    CGImageDestinationFinalize(dest)
    return mutableData as Data
}

// MARK: - 1. FileMaterializer Tests

final class FileMaterializerTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("nt-mat-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        super.tearDown()
    }

    func testRemoteCacheHitAndInvalidationOnMtimeChange() async throws {
        let backend = MockFileBackend()
        backend.putFile(nodeId: "host-a", path: "/srv/report.txt", data: Data("v1".utf8), modifiedUnix: 100)

        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache")))
        let refV1 = FileTransferRef(nodeId: "host-a", path: "/srv/report.txt", name: "report.txt", isDirectory: false, size: 2, modifiedUnix: 100)

        let url1 = try await mat.materialize(refV1)
        XCTAssertEqual(url1.lastPathComponent, "report.txt")
        XCTAssertEqual(try Data(contentsOf: url1), Data("v1".utf8))
        XCTAssertEqual(backend.downloadCalls, 1)

        // Second request hits cache immediately!
        let url2 = try await mat.materialize(refV1)
        XCTAssertEqual(url1, url2)
        XCTAssertEqual(backend.downloadCalls, 1)

        // Updated file (new mtime/size) invalidates cache cleanly!
        backend.putFile(nodeId: "host-a", path: "/srv/report.txt", data: Data("version-2".utf8), modifiedUnix: 200)
        let refV2 = FileTransferRef(nodeId: "host-a", path: "/srv/report.txt", name: "report.txt", isDirectory: false, size: 9, modifiedUnix: 200)
        let url3 = try await mat.materialize(refV2)
        XCTAssertEqual(try Data(contentsOf: url3), Data("version-2".utf8))
        XCTAssertEqual(backend.downloadCalls, 2)
    }

    func testConcurrentRequestCoalescing() async throws {
        let backend = MockFileBackend()
        backend.setArtificialDownloadDelayMs(80)
        backend.putFile(nodeId: "host-a", path: "/srv/big.bin", data: Data(repeating: 0xAB, count: 4096), modifiedUnix: 500)

        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache")))
        let ref = FileTransferRef(nodeId: "host-a", path: "/srv/big.bin", name: "big.bin", isDirectory: false, size: 4096, modifiedUnix: 500)

        // Launch 4 concurrent materializations simultaneously -> must share ONE backend download!
        async let u1 = mat.materialize(ref)
        async let u2 = mat.materialize(ref)
        async let u3 = mat.materialize(ref)
        async let u4 = mat.materialize(ref)
        let urls = try await [u1, u2, u3, u4]

        XCTAssertEqual(Set(urls).count, 1)
        XCTAssertEqual(backend.downloadCalls, 1)
    }

    @MainActor
    func testBlockingMaterializeOnMainActorNeverDeadlocks() throws {
        let backend = MockFileBackend()
        backend.setArtificialDownloadDelayMs(25)
        backend.putFile(nodeId: "host-a", path: "/srv/sync.txt", data: Data("no deadlock".utf8), modifiedUnix: 123)

        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache")))
        let ref = FileTransferRef(nodeId: "host-a", path: "/srv/sync.txt", name: "sync.txt", isDirectory: false, size: 11, modifiedUnix: 123)

        let url = try mat.materializeBlocking(ref, timeout: 5)
        XCTAssertEqual(try Data(contentsOf: url), Data("no deadlock".utf8))
        XCTAssertEqual(backend.downloadCalls, 1)
    }

    func testRecursiveRemoteDirectoryMaterialization() async throws {
        let backend = MockFileBackend()
        backend.putFile(nodeId: "host-a", path: "/proj/a.txt", data: Data("AAA".utf8))
        backend.putFile(nodeId: "host-a", path: "/proj/sub/b.txt", data: Data("BBB".utf8))

        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache")))
        let dirRef = FileTransferRef(nodeId: "host-a", path: "/proj", name: "proj", isDirectory: true)

        let localDir = try await mat.materialize(dirRef)
        XCTAssertEqual(localDir.lastPathComponent, "proj")
        XCTAssertEqual(try Data(contentsOf: localDir.appendingPathComponent("a.txt")), Data("AAA".utf8))
        XCTAssertEqual(try Data(contentsOf: localDir.appendingPathComponent("sub/b.txt")), Data("BBB".utf8))
    }
}

// MARK: - 2. FileClipboardService Tests (Real macOS NSPasteboard On-Demand Download!)

#if canImport(AppKit)
final class FileClipboardServiceTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("nt-clip-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        super.tearDown()
    }

    @MainActor
    func testLazyOnDemandRemoteFileCopyAndSystemPaste() throws {
        let backend = MockFileBackend()
        let pngBytes = makeTestPNG(width: 32, height: 16)
        backend.putFile(nodeId: "host-a", path: "/srv/design.png", data: pngBytes, modifiedUnix: 777)

        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache")))
        // Disable background prewarm here to strictly verify lazy zero-download copy semantics.
        let clipboard = FileClipboardService(materializer: mat, prewarmLimitBytes: 0)
        let pb = NSPasteboard(name: .init("moe.lyn.nyaterminal.test.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }

        let ref = FileTransferRef(
            nodeId: "host-a",
            path: "/srv/design.png",
            name: "design.png",
            isDirectory: false,
            size: UInt64(pngBytes.count),
            modifiedUnix: 777
        )

        // 1. Copy remote file -> ZERO bytes downloaded at copy time!
        clipboard.copyFiles([ref], to: pb)
        XCTAssertEqual(backend.downloadCalls, 0, "⌘C must NOT download remote files eagerly!")

        // 2. Context menu check (`hasPasteableFileOrImage`) -> still ZERO downloads!
        XCTAssertTrue(clipboard.hasPasteableFileOrImage(in: pb))
        XCTAssertEqual(backend.downloadCalls, 0, "Checking pasteboard types must NOT trigger lazy download!")

        // 3. Internal NyaTerminal paste (`readPayload`) -> reads NyaPasteboardType.fileRefs with ZERO downloads!
        let internalPayload = clipboard.readPayload(from: pb)
        if case .nyaFiles(let refs) = internalPayload {
            XCTAssertEqual(refs, [ref])
        } else {
            XCTFail("Expected .nyaFiles payload, got \(String(describing: internalPayload))")
        }
        XCTAssertEqual(backend.downloadCalls, 0, "Internal NyaTerminal paste must read eager refs without downloading!")

        // 4. External system paste (Finder / Chrome / Slack requesting NSURL fileURLs) -> triggers ON-DEMAND download!
        let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        XCTAssertEqual(urls?.count, 1)
        let pastedURL = try XCTUnwrap(urls?.first)
        XCTAssertEqual(pastedURL.lastPathComponent, "design.png")
        XCTAssertEqual(try Data(contentsOf: pastedURL), pngBytes)
        XCTAssertEqual(backend.downloadCalls, 1, "System paste must download exactly once on demand!")

        // 5. Second system paste (e.g. pasting into another Finder folder or PNG request) -> hits cache!
        let pngData = pb.data(forType: .png)
        XCTAssertEqual(pngData, pngBytes)
        XCTAssertEqual(backend.downloadCalls, 1, "Subsequent paste should reuse materialized cache!")
    }

    @MainActor
    func testSmartTerminalPasteDoesNotHijackPlainTextWithPreviewTIFF() {
        let backend = MockFileBackend()
        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache")))
        // Disable background prewarm here to strictly verify lazy zero-download copy semantics.
        let clipboard = FileClipboardService(materializer: mat, prewarmLimitBytes: 0)
        let pb = NSPasteboard(name: .init("moe.lyn.nyaterminal.test.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }

        let png = makeTestPNG(width: 8, height: 8)
        pb.clearContents()
        pb.setString("hello terminal", forType: .string)
        pb.setData(png, forType: .png)

        // Smart ⌘V (`allowImageWhenPlainTextPresent: false`) defers to Ghostty bracketed text paste!
        XCTAssertNil(clipboard.readPayload(from: pb, allowImageWhenPlainTextPresent: false))
        // Explicit ⇧⌘V (`allowImageWhenPlainTextPresent: true`) extracts the image cleanly!
        if case .dataItems(let items) = clipboard.readPayload(from: pb, allowImageWhenPlainTextPresent: true),
           items.count == 1 {
            XCTAssertEqual(items[0].data, png)
            XCTAssertTrue(items[0].isImage)
        } else {
            XCTFail("Expected single .dataItems image when allowImageWhenPlainTextPresent is true")
        }
    }

    @MainActor
    func testDragOutWriterExposesBothPromiseAndInternalFileRef() {
        let backend = MockFileBackend()
        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache")))
        let clipboard = FileClipboardService(materializer: mat)

        let remoteRef = FileTransferRef(nodeId: "host-a", path: "/srv/video.mp4", name: "video.mp4", isDirectory: false, size: 1024)
        let writer = clipboard.makeDragOutWriter(for: remoteRef)

        let pb = NSPasteboard(name: .init("moe.lyn.nyaterminal.drag.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.writeObjects([writer])

        let payload = clipboard.readPayload(from: pb)
        if case .nyaFiles(let refs) = payload {
            XCTAssertEqual(refs, [remoteRef])
        } else {
            XCTFail("Expected drag-out writer to advertise NyaPasteboardType.fileRefs for zero-download internal drops")
        }
        XCTAssertEqual(backend.downloadCalls, 0)
    }

    @MainActor
    func testMultiFileAndRemoteDirectoryLazyCopyAndSystemPaste() throws {
        let backend = MockFileBackend()
        backend.putFile(nodeId: "host-a", path: "/batch/one.txt", data: Data("ONE".utf8), modifiedUnix: 10)
        backend.putFile(nodeId: "host-a", path: "/batch/two.txt", data: Data("TWO".utf8), modifiedUnix: 20)
        backend.putFile(nodeId: "host-a", path: "/batch/folder/nested.txt", data: Data("NESTED".utf8), modifiedUnix: 30)

        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache")))
        let clipboard = FileClipboardService(materializer: mat, prewarmLimitBytes: 0)
        let pb = NSPasteboard(name: .init("moe.lyn.nyaterminal.multi.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }

        let refs = [
            FileTransferRef(nodeId: "host-a", path: "/batch/one.txt", name: "one.txt", isDirectory: false, size: 3, modifiedUnix: 10),
            FileTransferRef(nodeId: "host-a", path: "/batch/two.txt", name: "two.txt", isDirectory: false, size: 3, modifiedUnix: 20),
            FileTransferRef(nodeId: "host-a", path: "/batch/folder", name: "folder", isDirectory: true, size: 0, modifiedUnix: 30),
        ]

        // Zero downloads at copy time!
        clipboard.copyFiles(refs, to: pb)
        XCTAssertEqual(backend.downloadCalls, 0)

        // System Finder paste reads all 3 NSURLs -> downloads all on demand preserving exact filenames & tree!
        let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        XCTAssertEqual(urls?.count, 3)
        let byName = Dictionary(uniqueKeysWithValues: (urls ?? []).map { ($0.lastPathComponent, $0) })
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(byName["one.txt"])), Data("ONE".utf8))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(byName["two.txt"])), Data("TWO".utf8))
        let folderURL = try XCTUnwrap(byName["folder"])
        XCTAssertEqual(try Data(contentsOf: folderURL.appendingPathComponent("nested.txt")), Data("NESTED".utf8))
    }

    @MainActor
    func testSmallRegularFilePrewarmsAsynchronouslyWhileLargeFilesAndDirsStayLazy() async throws {
        let backend = MockFileBackend()
        backend.putFile(nodeId: "host-a", path: "/srv/small.txt", data: Data("HI".utf8), modifiedUnix: 10)
        backend.putFile(nodeId: "host-a", path: "/srv/large.bin", data: Data(repeating: 0xAB, count: 64), modifiedUnix: 20)
        backend.putFile(nodeId: "host-a", path: "/srv/dir/a.txt", data: Data("A".utf8), modifiedUnix: 30)

        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("prewarm-cache")))
        let clipboard = FileClipboardService(materializer: mat, prewarmLimitBytes: 16)
        let pb = NSPasteboard(name: .init("moe.lyn.nyaterminal.prewarm.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }

        let refs = [
            FileTransferRef(nodeId: "host-a", path: "/srv/small.txt", name: "small.txt", isDirectory: false, size: 2, modifiedUnix: 10),
            FileTransferRef(nodeId: "host-a", path: "/srv/large.bin", name: "large.bin", isDirectory: false, size: 64, modifiedUnix: 20),
            FileTransferRef(nodeId: "host-a", path: "/srv/dir", name: "dir", isDirectory: true, size: 0, modifiedUnix: 30),
        ]
        clipboard.copyFiles(refs, to: pb)

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline && backend.downloadCalls < 1 {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(backend.downloadCalls, 1, "Only small regular file (<= limit) should prewarm asynchronously")
        XCTAssertNotNil(mat.cachedURL(for: refs[0]))
        XCTAssertNil(mat.cachedURL(for: refs[1]))
        XCTAssertNil(mat.cachedURL(for: refs[2]))
    }

    func testSanitizePathTraversalInDataUploadAndUniqueLocalURL() async throws {
        let backend = MockFileBackend()
        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("san-cache")))
        let svc = FileTransferService(backend: backend, materializer: mat)

        let created = try await svc.pasteIntoDirectory(
            payload: .dataItems([ClipboardDataItem(data: Data("x".utf8), fileName: "../../.ssh/authorized_keys")]),
            targetNodeId: "host-a",
            targetDirectory: "/tmp/safe"
        )
        XCTAssertEqual(created.count, 1)
        XCTAssertEqual(
            URL(fileURLWithPath: created[0]).deletingLastPathComponent().path,
            "/tmp/safe",
            "Upload path must remain confined inside targetDirectory: \(created[0])"
        )
        XCTAssertNotEqual(URL(fileURLWithPath: created[0]).lastPathComponent, "..")

        let safeLocal = FileTransferService.uniqueLocalURL(in: tempRoot, preferredName: "..")
        XCTAssertEqual(safeLocal.deletingLastPathComponent().standardizedFileURL, tempRoot.standardizedFileURL)
        XCTAssertEqual(safeLocal.lastPathComponent, "file")
    }
}
#endif

// MARK: - 3. FileTransferService Tests (Shared Terminal + File Manager Transfers)

final class FileTransferServiceTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("nt-tx-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        super.tearDown()
    }

    func testTerminalIngestSameNodeZeroTransferAndCrossNodeTransfer() async throws {
        let backend = MockFileBackend()
        backend.putFile(nodeId: "host-a", path: "/data/notes.md", data: Data("# Notes".utf8), modifiedUnix: 10)
        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache")))
        let svc = FileTransferService(backend: backend, materializer: mat)

        let ref = FileTransferRef(nodeId: "host-a", path: "/data/notes.md", name: "notes.md", isDirectory: false, size: 7, modifiedUnix: 10)

        // Same host -> instant path return, zero download/upload!
        let sameNodePaths = try await svc.ingestForTerminal(payload: .nyaFiles([ref]), targetNodeId: "host-a")
        XCTAssertEqual(sameNodePaths, ["/data/notes.md"])
        XCTAssertEqual(backend.downloadCalls, 0)
        XCTAssertEqual(backend.uploadCalls, 0)

        // Different host -> downloads from host-a and uploads to host-b!
        let crossNodePaths = try await svc.ingestForTerminal(payload: .nyaFiles([ref]), targetNodeId: "host-b")
        XCTAssertEqual(crossNodePaths, ["/tmp/nyaterminal-drops/notes.md"])
        XCTAssertEqual(backend.downloadCalls, 1)
        XCTAssertEqual(backend.uploadCalls, 1)
        XCTAssertEqual(backend.fileData(nodeId: "host-b", path: "/tmp/nyaterminal-drops/notes.md"), Data("# Notes".utf8))
    }

    func testRecursiveLocalFolderUploadAndImagePaste() async throws {
        let localFolder = tempRoot.appendingPathComponent("MyAssets", isDirectory: true)
        let sub = localFolder.appendingPathComponent("icons", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("root".utf8).write(to: localFolder.appendingPathComponent("index.txt"))
        try Data("icon".utf8).write(to: sub.appendingPathComponent("app.svg"))

        let backend = MockFileBackend()
        backend.putDirectory(nodeId: "host-a", path: "/workspace")
        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache")))
        let svc = FileTransferService(backend: backend, materializer: mat)

        let uploaded = try await svc.pasteIntoDirectory(
            payload: .localURLs([localFolder]),
            targetNodeId: "host-a",
            targetDirectory: "/workspace"
        )
        XCTAssertEqual(uploaded, ["/workspace/MyAssets"])
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: "/workspace/MyAssets/index.txt"), Data("root".utf8))
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: "/workspace/MyAssets/icons/app.svg"), Data("icon".utf8))

        // Clipboard image paste into remote directory
        let png = makeTestPNG(width: 10, height: 10)
        let pastedImg = try await svc.pasteIntoDirectory(
            payload: .imageData(png, fileName: "shot.png"),
            targetNodeId: "host-a",
            targetDirectory: "/workspace"
        )
        XCTAssertEqual(pastedImg, ["/workspace/shot.png"])
        XCTAssertEqual(backend.fileData(nodeId: "host-a", path: "/workspace/shot.png"), png)
    }

    func testPreventPastingFolderIntoItself() async {
        let backend = MockFileBackend()
        backend.putFile(nodeId: "host-a", path: "/a/b/c.txt", data: Data("x".utf8))
        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache")))
        let svc = FileTransferService(backend: backend, materializer: mat)

        let folderRef = FileTransferRef(nodeId: "host-a", path: "/a", name: "a", isDirectory: true)
        do {
            _ = try await svc.pasteIntoDirectory(payload: .nyaFiles([folderRef]), targetNodeId: "host-a", targetDirectory: "/a/b")
            XCTFail("Expected invalidPath error when copying folder into its own descendant")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Cannot copy folder"))
        }
    }
}

// MARK: - 4. FileBrowserModel, Cache & Sorting Performance Tests

@MainActor
final class FileBrowserModelTests: XCTestCase {
    func testDirectoryCacheFilterSortAndNavigationHistory() async throws {
        let backend = MockFileBackend()
        backend.putDirectory(nodeId: "host-a", path: "/work/docs")
        backend.putFile(nodeId: "host-a", path: "/work/README.md", data: Data("readme".utf8), modifiedUnix: 200)
        backend.putFile(nodeId: "host-a", path: "/work/.env", data: Data("SECRET=1".utf8), modifiedUnix: 100)
        backend.putFile(nodeId: "host-a", path: "/work/app.swift", data: Data("func a() {}".utf8), modifiedUnix: 300)
        backend.putFile(nodeId: "host-a", path: "/work/docs/guide.md", data: Data("# Guide".utf8), modifiedUnix: 400)

        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("nt-fb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: cacheDir))
        let tx = FileTransferService(backend: backend, materializer: mat)
        let clip = FileClipboardService(materializer: mat)
        let prefs = AppPreferences()
        prefs.showHiddenFiles = false
        let model = FileBrowserModel(
            backend: backend,
            materializer: mat,
            transferService: tx,
            clipboardService: clip,
            preferences: prefs,
            transfers: TransferQueue(),
            nodeId: "host-a",
            initialPath: "/work"
        )

        model.load(path: "/work", recordHistory: false)
        try await waitUntil { !model.loading && !model.rows.isEmpty }

        // Hidden `.env` excluded, folders sorted first!
        XCTAssertEqual(model.rows.map(\.name), ["docs", "app.swift", "README.md"])
        let v1 = model.rowsVersion

        // Show hidden files -> `.env` appears and rowsVersion advances!
        model.showHidden = true
        XCTAssertTrue(model.rows.contains(where: { $0.name == ".env" }))
        XCTAssertGreaterThan(model.rowsVersion, v1)

        // Inline filter narrows immediately
        model.filterQuery = "swift"
        XCTAssertEqual(model.rows.map(\.name), ["app.swift"])
        model.filterQuery = ""

        // Navigate into subfolder -> Back / Forward stack works!
        let docsRow = try XCTUnwrap(model.rows.first(where: { $0.name == "docs" }))
        model.open(docsRow)
        try await waitUntil { model.resolvedPath == "/work/docs" && !model.loading }
        XCTAssertTrue(model.canGoBack)
        XCTAssertEqual(model.rows.map(\.name), ["guide.md"])

        model.goBack()
        // Instant cache hit on back navigation!
        XCTAssertEqual(model.resolvedPath, "/work")
        XCTAssertTrue(model.canGoForward)

        model.goForward()
        XCTAssertEqual(model.resolvedPath, "/work/docs")
    }

    func testLargeDirectoryFilterAndSortPerformance() {
        let now = Date()
        var entries: [FileRowItem] = []
        entries.reserveCapacity(5000)
        for i in 0..<5000 {
            let isDir = (i % 10 == 0)
            let name = isDir ? "dir-\(i)" : "file-\(5000 - i).swift"
            let kind = isDir ? "directory" : "file"
            let entry = CoreFileEntry(
                name: name,
                path: "/big/\(i)",
                kind: kind,
                size: UInt64(i * 128),
                modifiedUnix: Int64(1_700_000_000 + i),
                mode: 0o100644,
                symlinkTarget: nil
            )
            entries.append(FileRowItem(entry: entry, referenceNow: now))
        }

        let start = CFAbsoluteTimeGetCurrent()
        let sorted = FileBrowserModel.filterAndSort(
            entries: entries,
            showHidden: true,
            filterQuery: "",
            sort: FileSort(key: .size, ascending: false)
        )
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        XCTAssertEqual(sorted.count, 5000)
        XCTAssertTrue(sorted.first?.isDirectory == true)
        XCTAssertLessThan(elapsedMs, 500, "Sorting 5000 entries should stay fast (took \(elapsedMs)ms)")
    }

    private func waitUntil(timeoutSec: Double = 3.0, condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertTrue(condition(), "Timed out waiting for condition")
    }
}

// MARK: - 5. SVG Sandbox & Syntax Highlighter Tests

final class MarkdownAndSyntaxTests: XCTestCase {
    func testSandboxedSVGBuilderUsesDataImageCSPRemovesInlineScriptAndCapsSize() {
        let svgPayload = Data(#"<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script><circle r="10"/></svg>"#.utf8)
        let html = SandboxedSVGBuilder.buildHTML(fromData: svgPayload)
        XCTAssertNotNil(html)
        XCTAssertTrue(html?.contains("data:image/svg+xml;base64,") == true)
        XCTAssertTrue(html?.contains("script-src 'none'") == true)
        XCTAssertTrue(html?.contains("no-referrer") == true)
        XCTAssertFalse(html?.contains("<script>alert(1)</script>") == true)

        // > 16 MiB SVG must be rejected cleanly
        let huge = Data(count: Int(SandboxedSVGBuilder.maxSVGBytes) + 1)
        XCTAssertNil(SandboxedSVGBuilder.buildHTML(fromData: huge))
    }

    func testSyntaxHighlighterComputeRunsMatchesInPlaceColoring() {
        let code = "func hello() -> Int {\n    // comment\n    return 42\n}\n"
        let runs = SyntaxHighlighter.computeHighlightRuns(code, fileExtension: "swift")
        XCTAssertTrue(runs.contains(where: { $0.kind == .keyword }))
        XCTAssertTrue(runs.contains(where: { $0.kind == .comment }))
        XCTAssertTrue(runs.contains(where: { $0.kind == .number }))
    }

    func testSyntaxHighlighterMultiLineCommentsAndBackwardsCompatibility() {
        let single = SyntaxHighlighter.highlight(line: "func hello() -> Int { return 42 }", fileExtension: "swift")
        XCTAssertFalse(single.characters.isEmpty)

        let rustCode = """
        /* multi-line
           block comment */
        #[derive(Debug)]
        pub fn answer() -> u32 { 42 }
        """
        let highlighted = SyntaxHighlighter.highlightDocument(rustCode, fileExtension: "rs", isDark: true)
        XCTAssertEqual(highlighted.string, rustCode)

        // Ensure multiple foreground colors were applied across comment, attribute, keyword, and number
        var colors = Set<String>()
        highlighted.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: highlighted.length)) { val, _, _ in
            if let val { colors.insert(String(describing: val)) }
        }
        XCTAssertGreaterThanOrEqual(colors.count, 4)
    }
}

// MARK: - 6. Unified PreviewSession Tests (Image, Markdown, Extensionless UTF-8, Binary, Sibling Navigation)

@MainActor
final class PreviewSessionTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("nt-prev-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        super.tearDown()
    }

    func testUnifiedPreviewSwitchesSeamlesslyAcrossImageMarkdownTextAndBinary() async throws {
        let backend = MockFileBackend()
        let png = makeTestPNG(width: 64, height: 32)
        backend.putFile(nodeId: "host-a", path: "/mix/01-hero.png", data: png, modifiedUnix: 1)
        backend.putFile(nodeId: "host-a", path: "/mix/02-readme.md", data: Data("# Hello\n\nWorld".utf8), modifiedUnix: 2)
        backend.putFile(nodeId: "host-a", path: "/mix/03-script", data: Data("#!/bin/sh\necho ok\n".utf8), modifiedUnix: 3)
        backend.putFile(nodeId: "host-a", path: "/mix/04-blob.dat", data: Data([0x00, 0xFF, 0x01, 0x02, 0x00]), modifiedUnix: 4)

        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache")))
        let tx = FileTransferService(backend: backend, materializer: mat)
        let clip = FileClipboardService(materializer: mat)
        let session = PreviewSession(
            backend: backend,
            materializer: mat,
            transferService: tx,
            clipboardService: clip,
            preferences: AppPreferences()
        )

        let items = [
            PreviewItem(nodeId: "host-a", path: "/mix/01-hero.png", size: UInt64(png.count), modifiedUnix: 1),
            PreviewItem(nodeId: "host-a", path: "/mix/02-readme.md", size: 14, modifiedUnix: 2),
            PreviewItem(nodeId: "host-a", path: "/mix/03-script", size: 18, modifiedUnix: 3),
            PreviewItem(nodeId: "host-a", path: "/mix/04-blob.dat", size: 5, modifiedUnix: 4),
        ]

        // 1. Image preview with exact dimensions metadata + zoom/rotate transforms
        session.open(items: items, selected: items[0])
        try await waitUntil {
            if case .image = session.contentState { return true }
            return false
        }
        if case .image(let imgContent) = session.contentState {
            XCTAssertEqual(imgContent.metadata.pixelWidth, 64)
            XCTAssertEqual(imgContent.metadata.pixelHeight, 32)
            XCTAssertEqual(imgContent.metadata.formatName, "PNG")
            XCTAssertTrue(imgContent.metadata.hasAlpha)
        }
        session.imageTransform.zoom(by: 2.0)
        session.imageTransform.rotateClockwise()
        XCTAssertEqual(session.imageTransform.normalizedRotationDegrees, 90)
        XCTAssertFalse(session.imageTransform.isFitMode)

        // 2. Flip Next -> Markdown preview (auto-resets image transform, supports Rendered ↔ Source toggle!)
        session.goNext()
        try await waitUntil {
            if case .text(let t) = session.contentState { return t.isMarkdown }
            return false
        }
        XCTAssertEqual(session.imageTransform, ImageTransformState())
        XCTAssertEqual(session.markdownMode, .rendered)
        session.toggleMarkdownMode()
        XCTAssertEqual(session.markdownMode, .source)

        // 3. Flip Next -> Extensionless UTF-8 file automatically sniffed as readable text!
        session.goNext()
        try await waitUntil {
            if case .text(let t) = session.contentState { return t.text.contains("echo ok") }
            return false
        }

        // 4. Flip Next -> Binary file with NUL bytes opens cleanly as binary inspector + hex sample!
        session.goNext()
        try await waitUntil {
            if case .binary = session.contentState { return true }
            return false
        }
        if case .binary(let bin) = session.contentState {
            XCTAssertEqual(bin.sampleBytes.count, 5)
            XCTAssertTrue(bin.canTryText)
        }
        XCTAssertFalse(session.canGoNext)
        XCTAssertTrue(session.canGoPrevious)
    }

    func testVideoAndAudioPreviewRoutingSmallCachedVsLargeRemoteStream() async throws {
        let backend = MockFileBackend()
        backend.putFile(nodeId: "host-a", path: "/media/clip.mp4", data: Data(repeating: 0x11, count: 1024), modifiedUnix: 10)
        backend.putFile(nodeId: "host-a", path: "/media/song.mp3", data: Data(repeating: 0x22, count: 512), modifiedUnix: 11)

        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache")))
        let tx = FileTransferService(backend: backend, materializer: mat)
        let clip = FileClipboardService(materializer: mat)
        let session = PreviewSession(
            backend: backend,
            materializer: mat,
            transferService: tx,
            clipboardService: clip,
            preferences: AppPreferences()
        )

        // 1. Small remote video (<= 12 MB) materializes cleanly into local file for smooth scrubbing
        let smallVideo = PreviewItem(nodeId: "host-a", path: "/media/clip.mp4", size: 1024, modifiedUnix: 10)
        session.open(items: [smallVideo], selected: smallVideo)
        try await waitUntil {
            if case .media = session.contentState { return true }
            return false
        }
        if case .media(let media) = session.contentState {
            XCTAssertFalse(media.isAudioOnly)
            if case .localFile(let url) = media.source {
                XCTAssertEqual(url.lastPathComponent, "clip.mp4")
            } else {
                XCTFail("Expected small remote video to materialize to local file")
            }
        }

        // 2. Large remote video (> 12 MB) routes directly to on-demand RemoteAVAssetResourceLoader streaming!
        let largeSize: UInt64 = 120 * 1024 * 1024
        let bigVideo = PreviewItem(nodeId: "host-a", path: "/media/movie.mp4", size: largeSize, modifiedUnix: 20)
        let dlBefore = backend.downloadCalls
        session.open(items: [bigVideo], selected: bigVideo)
        try await waitUntil {
            if case .media = session.contentState { return true }
            return false
        }
        if case .media(let media) = session.contentState {
            XCTAssertFalse(media.isAudioOnly)
            if case .remoteStream(let nid, let p, let name, let sz) = media.source {
                XCTAssertEqual(nid, "host-a")
                XCTAssertEqual(p, "/media/movie.mp4")
                XCTAssertEqual(name, "movie.mp4")
                XCTAssertEqual(sz, largeSize)
            } else {
                XCTFail("Expected large remote video to use on-demand .remoteStream")
            }
        }
        XCTAssertEqual(backend.downloadCalls, dlBefore, "Streaming large video must not download the whole file eagerly!")

        // 3. Audio file routes with isAudioOnly = true
        let song = PreviewItem(nodeId: "host-a", path: "/media/song.mp3", size: 512, modifiedUnix: 11)
        session.open(items: [song], selected: song)
        try await waitUntil {
            if case .media(let m) = session.contentState { return m.isAudioOnly }
            return false
        }
    }

    func testFileBrowserContextSwitchReusesSameModelAndRestoresSavedState() async throws {
        let backend = MockFileBackend()
        backend.putFile(nodeId: "host-a", path: "/alpha/a.txt", data: Data("a".utf8))
        backend.putFile(nodeId: "host-b", path: "/beta/b.txt", data: Data("b".utf8))

        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache")))
        let model = FileBrowserModel(
            backend: backend,
            materializer: mat,
            transferService: FileTransferService(backend: backend, materializer: mat),
            clipboardService: FileClipboardService(materializer: mat),
            preferences: AppPreferences(),
            transfers: TransferQueue(),
            nodeId: "host-a",
            initialPath: "/alpha"
        )
        model.load(path: "/alpha", recordHistory: false)
        try await waitUntil { model.rows.map(\.name) == ["a.txt"] }
        model.selection = ["/alpha/a.txt"]
        let savedAlpha = model.captureState()

        // Switch in-place to host-b without constructing a new model!
        model.switchContext(nodeId: "host-b", saved: nil, defaultPath: "/beta")
        try await waitUntil { model.rows.map(\.name) == ["b.txt"] }
        XCTAssertEqual(model.nodeId, "host-b")

        // Switch back to host-a using saved state -> instant cache hit & selection restored!
        model.switchContext(nodeId: "host-a", saved: savedAlpha, defaultPath: "/alpha")
        XCTAssertEqual(model.nodeId, "host-a")
        XCTAssertEqual(model.resolvedPath, "/alpha")
        XCTAssertEqual(model.rows.map(\.name), ["a.txt"])
        XCTAssertEqual(model.selection, ["/alpha/a.txt"])
    }

    #if canImport(AppKit)
    func testMacCodeEditorViewLaysOutAndDrawsVisibleTextPixelsInFullPreviewPanel() async throws {
        _ = NSApplication.shared
        let sample = """
        // Sample Rust file
        pub fn greet(name: &str) -> String {
            format!("Hello, {}! 中文 42", name)
        }
        """

        let backend = MockFileBackend()
        backend.putFile(nodeId: "host-a", path: "/repo/lib.rs", data: Data(sample.utf8), modifiedUnix: 100)
        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache")))
        let session = PreviewSession(
            backend: backend,
            materializer: mat,
            transferService: FileTransferService(backend: backend, materializer: mat),
            clipboardService: FileClipboardService(materializer: mat),
            preferences: AppPreferences()
        )
        let item = PreviewItem(nodeId: "host-a", path: "/repo/lib.rs", size: UInt64(sample.utf8.count), modifiedUnix: 100)

        let panel = NSPanel(
            contentRect: NSRect(x: 80, y: 80, width: 760, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.appearance = NSAppearance(named: .darkAqua)
        defer { panel.close() }

        let hosting = NSHostingView(
            rootView: UnifiedPreviewView(session: session, onClose: {}, onTogglePin: {})
                .preferredColorScheme(.dark)
        )
        panel.contentView = hosting
        panel.orderFrontRegardless()

        session.open(items: [item], selected: item, highlightLine: 2)
        try await waitUntil {
            if case .text = session.contentState { return true }
            return false
        }
        try? await Task.sleep(nanoseconds: 120_000_000)
        panel.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()

        // Render the ENTIRE NSHostingView (NOT just textView in isolation!) so unclipped gutter/header regressions are caught!
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let scale = max(1, rep.pixelsWide / max(1, Int(hosting.bounds.width)))

        func distinctColorsInRect(xRange: Range<Int>, yRange: Range<Int>) -> Int {
            var colors = Set<UInt32>()
            for y in stride(from: yRange.lowerBound * scale, to: min(rep.pixelsHigh, yRange.upperBound * scale), by: 2) {
                for x in stride(from: xRange.lowerBound * scale, to: min(rep.pixelsWide, xRange.upperBound * scale), by: 2) {
                    if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                        let key = (UInt32(c.redComponent * 255) << 16)
                            | (UInt32(c.greenComponent * 255) << 8)
                            | UInt32(c.blueComponent * 255)
                        colors.insert(key)
                    }
                }
            }
            return colors.count
        }

        // 1. Header bar must be clearly drawn at top (not obscured by NSScrollView/gutter)
        let headerColors = distinctColorsInRect(xRange: 80..<340, yRange: 4..<40)
        XCTAssertGreaterThan(headerColors, 8, "Expected visible preview header bar pixels, got \(headerColors)")

        // 2. Code text region (to the right of the line number gutter) must show rich syntax-highlighted text pixels!
        let codeColors = distinctColorsInRect(xRange: 64..<460, yRange: 52..<180)
        XCTAssertGreaterThan(codeColors, 8, "Expected visible syntax-highlighted text pixels inside NSHostingView, got \(codeColors)")

        // 3. Find bar opens and dismisses cleanly via MacCodeEditorView
        func findEditor(_ v: NSView) -> MacCodeEditorView? {
            if let ed = v as? MacCodeEditorView { return ed }
            for sub in v.subviews { if let f = findEditor(sub) { return f } }
            return nil
        }
        let editor = try XCTUnwrap(findEditor(hosting))
        XCTAssertEqual(editor.textView.string, sample)
        editor.openFindBar()
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertTrue(editor.dismissFindBarIfVisible())
        XCTAssertFalse(editor.dismissFindBarIfVisible())

        // 4. Word wrap + Light mode toggle keeps layout valid
        session.wordWrap = true
        panel.appearance = NSAppearance(named: .aqua)
        hosting.rootView = UnifiedPreviewView(session: session, onClose: {}, onTogglePin: {})
            .preferredColorScheme(.light)
        try? await Task.sleep(nanoseconds: 100_000_000)
        panel.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(editor.textView.frame.width, 400)
        XCTAssertGreaterThan(editor.textView.layoutManager?.numberOfGlyphs ?? 0, 20)
    }

    func testSyntaxHighlighterBlockPreservesSwiftUIForegroundColors() {
        let code = "public func answer() -> Int { return 42 }"
        let highlightedDark = SyntaxHighlighter.highlightBlock(code, language: "swift", isDark: true, fontSize: 13)
        let distinctDarkColors = Set(highlightedDark.runs.compactMap { $0.foregroundColor?.description })
        XCTAssertGreaterThanOrEqual(distinctDarkColors.count, 3, "Markdown/SwiftUI highlighted code blocks must preserve syntax colors!")

        let highlightedLight = SyntaxHighlighter.highlightBlock(code, language: "swift", isDark: false, fontSize: 13)
        let distinctLightColors = Set(highlightedLight.runs.compactMap { $0.foregroundColor?.description })
        XCTAssertGreaterThanOrEqual(distinctLightColors.count, 3)
    }

    func testPreviewSessionCancelStopsActiveMediaAndFitScaleZoomSmooth() async throws {
        // 1. Zooming from Fit mode scales relative to `fitScale`, never jumping abruptly from 100%!
        var transform = ImageTransformState()
        transform.fitScale = 0.40
        transform.zoom(by: 1.25)
        XCTAssertFalse(transform.isFitMode)
        XCTAssertEqual(transform.scale, 0.50, accuracy: 0.001)
        XCTAssertFalse(transform.isDefaultView)
        transform.resetAll()
        XCTAssertTrue(transform.isDefaultView)

        // 2. Closing preview (cancelAll) unmounts active media state immediately so audio stops!
        let backend = MockFileBackend()
        backend.putFile(nodeId: "host-a", path: "/media/clip.mp3", data: Data(repeating: 0xAA, count: 64), modifiedUnix: 10)
        let mat = FileMaterializer(backend: backend, config: .init(cacheRoot: tempRoot.appendingPathComponent("cache-media")))
        let session = PreviewSession(
            backend: backend,
            materializer: mat,
            transferService: FileTransferService(backend: backend, materializer: mat),
            clipboardService: FileClipboardService(materializer: mat),
            preferences: AppPreferences()
        )
        let item = PreviewItem(nodeId: "host-a", path: "/media/clip.mp3", size: 64, modifiedUnix: 10)
        session.open(items: [item], selected: item)
        try await waitUntil {
            if case .media = session.contentState { return true }
            return false
        }
        session.cancelAll()
        if case .media = session.contentState {
            XCTFail("cancelAll() must unmount .media state so AVPlayer stops immediately on close")
        }
    }
    #endif

    private func waitUntil(timeoutSec: Double = 3.0, condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertTrue(condition(), "Timed out waiting for PreviewSession state")
    }
}

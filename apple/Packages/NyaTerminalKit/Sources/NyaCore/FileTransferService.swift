import Foundation

/// Unified file ingestion, upload, download, and cross-node transfer orchestrator shared by
/// BOTH the File Manager (paste, drag-in, download) AND the Terminal (⌘V / ⇧⌘V / drag-in).
public final class FileTransferService: Sendable {
    public let backend: any FileBackendProtocol
    public let materializer: FileMaterializer

    public static let defaultTerminalDropDirectory = "/tmp/nyaterminal-drops"

    public init(backend: any FileBackendProtocol, materializer: FileMaterializer) {
        self.backend = backend
        self.materializer = materializer
    }

    // MARK: - Terminal Ingestion (Paste & Drop → Escaped Paths)

    /// Ingests a clipboard or drag payload into the target terminal's host, returning the resulting
    /// paths on `targetNodeId` ready for `shellQuotePath`.
    ///
    /// Fast paths:
    /// - NyaTerminal file refs already on `targetNodeId` return their remote path immediately (zero transfer!).
    /// - Local Finder URLs targeting `"local"` return their local path immediately (zero copy!).
    /// - Cross-node refs & remote uploads stream seamlessly via `FileMaterializer` + recursive upload.
    public func ingestForTerminal(
        payload: ClipboardFilePayload,
        targetNodeId: String,
        dropDirectory: String = FileTransferService.defaultTerminalDropDirectory
    ) async throws -> [String] {
        switch payload {
        case .nyaFiles(let refs):
            var resultPaths: [String] = []
            for ref in refs {
                if ref.nodeId == targetNodeId {
                    resultPaths.append(ref.path)
                } else {
                    let localURL = try await materializer.materialize(ref, trackTransfer: true)
                    let destPath = try await transferLocalURL(
                        localURL,
                        preferredName: ref.name,
                        toNodeId: targetNodeId,
                        targetDirectory: dropDirectory
                    )
                    resultPaths.append(destPath)
                }
            }
            return resultPaths

        case .localURLs(let urls):
            if targetNodeId == "local" {
                return urls.map(\.path)
            }
            var resultPaths: [String] = []
            for url in urls {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let destPath = try await transferLocalURL(
                    url,
                    preferredName: url.lastPathComponent,
                    toNodeId: targetNodeId,
                    targetDirectory: dropDirectory
                )
                resultPaths.append(destPath)
            }
            return resultPaths

        case .imageData(let pngData, let fileName):
            let finalPath = try await writeImageData(
                pngData,
                fileName: fileName,
                toNodeId: targetNodeId,
                targetDirectory: dropDirectory
            )
            return [finalPath]
        }
    }

    // MARK: - File Manager Paste & Drag-In (Into a Target Directory)

    /// Pastes or drops a payload into `targetDirectory` on `targetNodeId`, using conflict-safe `"rename"`
    /// semantics so existing files are never overwritten unexpectedly.
    /// Returns the created destination paths on `targetNodeId`.
    public func pasteIntoDirectory(
        payload: ClipboardFilePayload,
        targetNodeId: String,
        targetDirectory: String
    ) async throws -> [String] {
        switch payload {
        case .nyaFiles(let refs):
            var created: [String] = []
            for ref in refs {
                // Guard against pasting a directory into itself or one of its descendants.
                if ref.isDirectory && ref.nodeId == targetNodeId {
                    let normalizedSrc = Self.normalizePath(ref.path)
                    let normalizedDst = Self.normalizePath(targetDirectory)
                    if normalizedDst == normalizedSrc || normalizedDst.hasPrefix(normalizedSrc + "/") {
                        throw FileInfraError.invalidPath("Cannot copy folder '\(ref.name)' into itself")
                    }
                }
                let localURL = try await materializer.materialize(ref, trackTransfer: true)
                let destPath = try await transferLocalURL(
                    localURL,
                    preferredName: ref.name,
                    toNodeId: targetNodeId,
                    targetDirectory: targetDirectory
                )
                created.append(destPath)
            }
            return created

        case .localURLs(let urls):
            var created: [String] = []
            for url in urls {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let destPath = try await transferLocalURL(
                    url,
                    preferredName: url.lastPathComponent,
                    toNodeId: targetNodeId,
                    targetDirectory: targetDirectory
                )
                created.append(destPath)
            }
            return created

        case .imageData(let pngData, let fileName):
            let finalPath = try await writeImageData(
                pngData,
                fileName: fileName,
                toNodeId: targetNodeId,
                targetDirectory: targetDirectory
            )
            return [finalPath]
        }
    }

    // MARK: - Explicit Download to Local Destination

    /// Downloads one or more remote/local refs (files or folders) into `localDirectory`.
    public func downloadItems(_ refs: [FileTransferRef], to localDirectory: URL) async throws -> [URL] {
        let fm = FileManager.default
        try fm.createDirectory(at: localDirectory, withIntermediateDirectories: true)
        var outputs: [URL] = []

        for ref in refs {
            let destURL = Self.uniqueLocalURL(in: localDirectory, preferredName: ref.name)
            if ref.isLocal {
                try fm.copyItem(at: URL(fileURLWithPath: ref.path), to: destURL)
                outputs.append(destURL)
            } else if ref.isDirectory {
                let cachedDir = try await materializer.materialize(ref, trackTransfer: true)
                try fm.copyItem(at: cachedDir, to: destURL)
                outputs.append(destURL)
            } else {
                _ = try await backend.downloadFile(
                    nodeId: ref.nodeId,
                    remotePath: ref.path,
                    localPath: destURL.path,
                    trackTransfer: true
                )
                outputs.append(destURL)
            }
        }
        return outputs
    }

    // MARK: - Low-Level Helpers (Local Copy + Recursive Remote Upload)

    private func transferLocalURL(
        _ localURL: URL,
        preferredName: String,
        toNodeId targetNodeId: String,
        targetDirectory: String
    ) async throws -> String {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: localURL.path, isDirectory: &isDir) else {
            throw FileInfraError.fileNotFound(localURL.path)
        }

        if targetNodeId == "local" {
            let destDir = URL(fileURLWithPath: Self.expandLocalTilde(targetDirectory), isDirectory: true)
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
            let destURL = Self.uniqueLocalURL(in: destDir, preferredName: preferredName)
            try fm.copyItem(at: localURL, to: destURL)
            return destURL.path
        }

        if !isDir.boolValue {
            let remotePath = Self.joinPath(targetDirectory, preferredName)
            let res = try await backend.uploadFile(
                nodeId: targetNodeId,
                localPath: localURL.path,
                remotePath: remotePath,
                policy: "rename"
            )
            return res.finalPath
        }

        // Recursive directory upload (preserving folder hierarchy using existing Upload RPC's `create_dir_all`).
        let baseRemoteFolder = try await resolveUniqueRemoteFolderName(
            nodeId: targetNodeId,
            parentDirectory: targetDirectory,
            preferredName: preferredName
        )

        let files = collectRegularFiles(under: localURL)
        if files.isEmpty {
            // Upload an empty directory placeholder is unnecessary if empty; create via tiny hidden probe? No —
            // avoid polluting empty directories; return the target folder path cleanly.
            return baseRemoteFolder
        }

        for (fileURL, relPath) in files {
            let remoteFile = Self.joinPath(baseRemoteFolder, relPath)
            _ = try await backend.uploadFile(
                nodeId: targetNodeId,
                localPath: fileURL.path,
                remotePath: remoteFile,
                policy: "overwrite"
            )
        }
        return baseRemoteFolder
    }

    private func writeImageData(
        _ pngData: Data,
        fileName: String,
        toNodeId targetNodeId: String,
        targetDirectory: String
    ) async throws -> String {
        if targetNodeId == "local" {
            let dir = URL(fileURLWithPath: Self.expandLocalTilde(targetDirectory), isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = Self.uniqueLocalURL(in: dir, preferredName: fileName)
            try pngData.write(to: dest, options: .atomic)
            return dest.path
        }

        let remotePath = Self.joinPath(targetDirectory, fileName)
        let res = try await backend.uploadBytes(
            nodeId: targetNodeId,
            data: pngData,
            fileName: fileName,
            remotePath: remotePath,
            policy: "rename"
        )
        return res.finalPath
    }

    private func resolveUniqueRemoteFolderName(
        nodeId: String,
        parentDirectory: String,
        preferredName: String
    ) async throws -> String {
        let existingNames: Set<String>
        if let listing = try? await backend.listDir(nodeId: nodeId, path: parentDirectory) {
            existingNames = Set(listing.entries.map(\.name))
        } else {
            existingNames = []
        }

        if !existingNames.contains(preferredName) {
            return Self.joinPath(parentDirectory, preferredName)
        }
        for idx in 1..<10_000 {
            let candidate = "\(preferredName) (\(idx))"
            if !existingNames.contains(candidate) {
                return Self.joinPath(parentDirectory, candidate)
            }
        }
        return Self.joinPath(parentDirectory, "\(preferredName)-\(UUID().uuidString.prefix(6))")
    }

    private func collectRegularFiles(under rootURL: URL) -> [(URL, String)] {
        let fm = FileManager.default
        let resolvedRoot = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        let rootPrefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
        guard let enumerator = fm.enumerator(
            at: resolvedRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ) else { return [] }

        var results: [(URL, String)] = []
        for case let itemURL as URL in enumerator {
            guard let vals = try? itemURL.resourceValues(forKeys: [.isRegularFileKey]),
                  vals.isRegularFile == true
            else { continue }
            let full = itemURL.standardizedFileURL.resolvingSymlinksInPath().path
            if full.hasPrefix(rootPrefix) {
                let rel = String(full.dropFirst(rootPrefix.count))
                results.append((itemURL, rel))
            }
        }
        return results
    }

    public static func uniqueLocalURL(in directory: URL, preferredName: String) -> URL {
        let fm = FileManager.default
        let safe = preferredName.replacingOccurrences(of: "/", with: "_")
        let initial = directory.appendingPathComponent(safe.isEmpty ? "file" : safe)
        if !fm.fileExists(atPath: initial.path) {
            return initial
        }
        let ns = safe as NSString
        let ext = ns.pathExtension
        let stem = ext.isEmpty ? safe : ns.deletingPathExtension
        for idx in 1..<10_000 {
            let candidateName = ext.isEmpty ? "\(stem) (\(idx))" : "\(stem) (\(idx)).\(ext)"
            let candidate = directory.appendingPathComponent(candidateName)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return directory.appendingPathComponent("\(stem)-\(UUID().uuidString.prefix(6))")
    }

    public static func joinPath(_ dir: String, _ child: String) -> String {
        if dir == "/" { return "/" + child }
        if dir.hasSuffix("/") { return dir + child }
        return dir + "/" + child
    }

    public static func normalizePath(_ raw: String) -> String {
        var s = raw
        while s.count > 1 && s.hasSuffix("/") {
            s.removeLast()
        }
        return s
    }

    private static func expandLocalTilde(_ path: String) -> String {
        #if os(macOS)
        if path == "~" { return NSHomeDirectory() }
        if path.hasPrefix("~/") { return NSHomeDirectory() + String(path.dropFirst()) }
        #endif
        return path
    }
}

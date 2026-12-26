import Foundation
import NyaCore
import os
import UniformTypeIdentifiers
import WebKit

// MARK: - MIME Type Mapping

public enum PreviewMIMEType {
    private static let explicitMap: [String: String] = [
        "html": "text/html; charset=utf-8",
        "htm": "text/html; charset=utf-8",
        "xhtml": "application/xhtml+xml; charset=utf-8",
        "css": "text/css; charset=utf-8",
        "js": "text/javascript; charset=utf-8",
        "mjs": "text/javascript; charset=utf-8",
        "cjs": "text/javascript; charset=utf-8",
        "json": "application/json; charset=utf-8",
        "map": "application/json; charset=utf-8",
        "xml": "application/xml; charset=utf-8",
        "svg": "image/svg+xml",
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "gif": "image/gif",
        "webp": "image/webp",
        "avif": "image/avif",
        "heic": "image/heic",
        "heif": "image/heif",
        "bmp": "image/bmp",
        "ico": "image/x-icon",
        "mp4": "video/mp4",
        "m4v": "video/x-m4v",
        "mov": "video/quicktime",
        "webm": "video/webm",
        "ogv": "video/ogg",
        "mkv": "video/x-matroska",
        "avi": "video/x-msvideo",
        "3gp": "video/3gpp",
        "mp3": "audio/mpeg",
        "m4a": "audio/mp4",
        "wav": "audio/wav",
        "ogg": "audio/ogg",
        "opus": "audio/opus",
        "aac": "audio/aac",
        "flac": "audio/flac",
        "aif": "audio/aiff",
        "aiff": "audio/aiff",
        "woff": "font/woff",
        "woff2": "font/woff2",
        "ttf": "font/ttf",
        "otf": "font/otf",
        "wasm": "application/wasm",
        "pdf": "application/pdf",
        "txt": "text/plain; charset=utf-8",
        "md": "text/markdown; charset=utf-8",
        "markdown": "text/markdown; charset=utf-8",
        "csv": "text/csv; charset=utf-8",
        "vtt": "text/vtt; charset=utf-8",
    ]

    public static func mimeType(for pathOrName: String) -> String {
        let ext = (pathOrName as NSString).pathExtension.lowercased()
        if let mapped = explicitMap[ext] {
            return mapped
        }
        if !ext.isEmpty, let ut = UTType(filenameExtension: ext), let preferred = ut.preferredMIMEType {
            return preferred
        }
        return "application/octet-stream"
    }
}

// MARK: - HTTP Byte Range Parser (RFC 7233)

public struct HTTPByteRange: Equatable, Sendable {
    public let start: UInt64
    public let endInclusive: UInt64

    public var length: UInt64 {
        (endInclusive - start) + 1
    }
}

public enum ByteRangeParseResult: Equatable, Sendable {
    case valid(HTTPByteRange)
    case unsatisfiable
    case invalid
}

public enum ByteRangeParser {
    /// Parses a single-range `Range: bytes=...` HTTP header against `totalSize`.
    /// Open-ended requests (`bytes=start-`) are capped to `maxOpenEndedLength` so WebKit/AVFoundation
    /// streams large remote videos smoothly in bounded chunks without buffering the entire file in RAM.
    public static func parse(
        header: String,
        totalSize: UInt64,
        maxOpenEndedLength: UInt64 = 2 * 1024 * 1024
    ) -> ByteRangeParseResult {
        guard totalSize > 0 else { return .unsatisfiable }
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return .invalid }

        let specList = String(trimmed.dropFirst(6))
        guard let firstSpec = specList.split(separator: ",", maxSplits: 1).first else {
            return .invalid
        }
        let spec = firstSpec.trimmingCharacters(in: .whitespaces)
        guard let dashIdx = spec.firstIndex(of: "-") else { return .invalid }

        let startPart = String(spec[..<dashIdx]).trimmingCharacters(in: .whitespaces)
        let endPart = String(spec[spec.index(after: dashIdx)...]).trimmingCharacters(in: .whitespaces)

        if startPart.isEmpty {
            // Suffix range: `bytes=-500`
            guard let suffix = UInt64(endPart), suffix > 0 else { return .invalid }
            let len = min(suffix, totalSize)
            let start = totalSize - len
            return .valid(HTTPByteRange(start: start, endInclusive: totalSize - 1))
        }

        guard let start = UInt64(startPart) else { return .invalid }
        if start >= totalSize {
            return .unsatisfiable
        }

        if endPart.isEmpty {
            // Open-ended range: `bytes=start-`
            let cappedEnd = min(totalSize - 1, start &+ max(1, maxOpenEndedLength) &- 1)
            return .valid(HTTPByteRange(start: start, endInclusive: cappedEnd))
        }

        guard let requestedEnd = UInt64(endPart) else { return .invalid }
        if requestedEnd < start {
            return .invalid
        }
        let clampedEnd = min(requestedEnd, totalSize - 1)
        return .valid(HTTPByteRange(start: start, endInclusive: clampedEnd))
    }
}

// MARK: - Bundled Offline App Assets Scheme Handler (`nya-app://`)

/// Serves bundled offline preview assets (`Resources/PreviewWeb`) to `WKWebView`, transparently
/// inflating raw-deflate `.z` payloads (e.g. `markdown-viewer.js.z`, `mermaid.min.js.z`) once into
/// a process-wide shared memory cache.
public final class PreviewAppAssetSchemeHandler: NSObject, WKURLSchemeHandler, @unchecked Sendable {
    public nonisolated static let scheme = "nya-app"
    public nonisolated static let markdownShellURL = URL(string: "nya-app://shell/markdown.html")!

    private nonisolated static let sharedBundleCache = OSAllocatedUnfairLock<[String: Data]>(initialState: [:])

    private let bundleRootURL: URL?
    private let usesSharedBundle: Bool
    private let localCacheLock = OSAllocatedUnfairLock<[String: Data]>(initialState: [:])

    public init(bundleRootURL: URL? = nil) {
        if let bundleRootURL {
            self.bundleRootURL = bundleRootURL
            self.usesSharedBundle = false
        } else {
            self.bundleRootURL = Bundle.module.url(forResource: "PreviewWeb", withExtension: nil)
            self.usesSharedBundle = true
        }
        super.init()
    }

    private nonisolated var activeCache: OSAllocatedUnfairLock<[String: Data]> {
        usesSharedBundle ? Self.sharedBundleCache : localCacheLock
    }

    /// Resolves and loads an asset relative to `PreviewWeb/`, returning `(data, mimeType)` or `nil`.
    public nonisolated func loadAsset(relativePath rawPath: String) -> (data: Data, mimeType: String)? {
        guard let root = bundleRootURL else { return nil }
        let cleaned = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleaned.isEmpty, !cleaned.contains(".."), !cleaned.contains("\0") else { return nil }

        let rootPath = root.standardizedFileURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"

        let directURL = root.appendingPathComponent(cleaned).standardizedFileURL
        guard directURL.path.hasPrefix(rootPrefix) else { return nil }

        // Normalize cache key strictly relative to bundle root so paths like `assets/././mermaid.min.js`
        // can never clone multi-MB entries under distinct keys in memory.
        let normalizedKey = String(directURL.path.dropFirst(rootPrefix.count))
        guard !normalizedKey.isEmpty else { return nil }

        let mime = PreviewMIMEType.mimeType(for: normalizedKey)
        if let cached = activeCache.withLock({ $0[normalizedKey] }) {
            return (cached, mime)
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: directURL.path), let data = try? Data(contentsOf: directURL) {
            activeCache.withLock { $0[normalizedKey] = data }
            return (data, mime)
        }

        // Transparently inflate compressed `.z` asset (RFC 1951 raw deflate via Foundation `.zlib`).
        let compressedURL = root.appendingPathComponent(normalizedKey + ".z").standardizedFileURL
        guard compressedURL.path.hasPrefix(rootPrefix),
              fm.fileExists(atPath: compressedURL.path),
              let compressedData = try? Data(contentsOf: compressedURL),
              let inflated = try? (compressedData as NSData).decompressed(using: .zlib) as Data
        else {
            return nil
        }

        activeCache.withLock { $0[normalizedKey] = inflated }
        return (inflated, mime)
    }

    public func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        // `url.path` is already percent-decoded by Foundation; avoid double-decoding.
        guard let asset = loadAsset(relativePath: url.path) else {
            let resp = HTTPURLResponse(
                url: url,
                statusCode: 404,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/plain; charset=utf-8"]
            )!
            urlSchemeTask.didReceive(resp)
            urlSchemeTask.didReceive(Data("Asset not found".utf8))
            urlSchemeTask.didFinish()
            return
        }

        let headers: [String: String] = [
            "Content-Type": asset.mimeType,
            "Content-Length": "\(asset.data.count)",
            "Cache-Control": "public, max-age=31536000, immutable",
        ]
        let resp = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        urlSchemeTask.didReceive(resp)
        urlSchemeTask.didReceive(asset.data)
        urlSchemeTask.didFinish()
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        // Synchronous memory/bundle reads finish immediately in `start`.
    }
}

// MARK: - Remote Host Virtual File System Scheme Handler (`nya-fs://`)

/// Proxies `nya-fs://<scope-token>/...` requests on-demand to remote `nyaterminald` hosts via
/// `FileBackendProtocol`, enforcing strict directory/grant isolation, sensitive dot-path protection,
/// and chunk-streamed HTTP 206 byte-range playback for `<video>` and `<audio>` elements.
///
/// Note: Directory confinement is lexical (remote host symlinks are resolved by `nyaterminald`).
public final class RemoteFileSchemeHandler: NSObject, WKURLSchemeHandler, @unchecked Sendable {
    public nonisolated static let scheme = "nya-fs"

    public struct MountScope: Sendable {
        public let token: String
        public let nodeId: String
        public let rootDirectory: String
        public let allowDirectoryAccess: Bool
        public let explicitGrants: [String: String]

        public init(
            token: String,
            nodeId: String,
            rootDirectory: String,
            allowDirectoryAccess: Bool,
            explicitGrants: [String: String] = [:]
        ) {
            self.token = token
            self.nodeId = nodeId
            self.rootDirectory = Self.normalizeDir(rootDirectory)
            self.allowDirectoryAccess = allowDirectoryAccess
            self.explicitGrants = explicitGrants
        }

        private static func normalizeDir(_ raw: String) -> String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return "/" }
            return RemoteFileSchemeHandler.normalizePOSIXPath(trimmed)
        }
    }

    public enum ResolvedTarget: Equatable, Sendable {
        case file(nodeId: String, remotePath: String, confinedRoot: String?)
        case forbidden
        case notFound
    }

    private final class TaskBox: @unchecked Sendable {
        let task: any WKURLSchemeTask
        let scopeToken: String
        var work: Task<Void, Never>?
        var isStopped: Bool = false
        var hasSentResponse: Bool = false

        init(task: any WKURLSchemeTask, scopeToken: String) {
            self.task = task
            self.scopeToken = scopeToken
        }
    }

    private struct State {
        var scopes: [String: MountScope] = [:]
        var activeTasks: [ObjectIdentifier: TaskBox] = [:]
        var rangeCaches: [String: RemoteByteRangeCache] = [:]
        var rangeCacheLRU: [String] = []
    }

    private let backend: any FileBackendProtocol
    private let stateLock = OSAllocatedUnfairLock<State>(initialState: State())
    #if os(iOS)
    private nonisolated static let maxRangeCaches = 4
    private nonisolated static let maxCachedChunksPerFile = 12 // 4 * 12 * 512 KiB = 24 MiB ceiling
    #else
    private nonisolated static let maxRangeCaches = 8
    private nonisolated static let maxCachedChunksPerFile = 32
    #endif
    private nonisolated static let maxFullDownloadBytes: UInt64 = 64 * 1024 * 1024
    private nonisolated static let readChunkSize: UInt32 = 512 * 1024

    /// Offline CSP attached to `nya-fs://` responses so previewed HTML/SVG can never exfiltrate
    /// data to external origins even when the user opts in to JavaScript for a session.
    public nonisolated static let htmlPreviewCSP =
        "default-src 'self' data: blob:; script-src 'self' 'unsafe-inline' blob:; style-src 'self' 'unsafe-inline' data:; img-src 'self' data: blob:; media-src 'self' data: blob:; font-src 'self' data: blob:; connect-src 'self'; frame-src 'none'; object-src 'none'; base-uri 'self'; form-action 'none';"

    /// Dot-directories, shell history, and credential/key files always blocked in preview scopes.
    private nonisolated static let blockedPathComponents: Set<String> = [
        ".ssh", ".gnupg", ".aws", ".kube", ".git", ".netrc", ".npmrc", ".pypirc",
        ".docker", ".config", ".local", ".git-credentials", ".htpasswd", ".pgpass",
        ".my.cnf", ".kubeconfig", ".zsh_history", ".bash_history", ".sh_history",
        ".python_history", ".node_repl_history", ".mysql_history", ".psql_history",
        "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", "authorized_keys", "known_hosts",
        "credentials", "keychain-db",
    ]

    private nonisolated static let blockedFileExtensions: Set<String> = [
        "pem", "key", "p12", "pfx", "jks", "kdbx", "ovpn", "keychain", "keychain-db",
    ]

    /// Returns `true` if any segment of `remotePath` references a sensitive credential/key/history path.
    public nonisolated static func isSensitivePath(_ remotePath: String) -> Bool {
        let segments = remotePath.split(separator: "/", omittingEmptySubsequences: true)
        for segSub in segments {
            let lower = String(segSub).lowercased()
            if blockedPathComponents.contains(lower) || lower == ".env" || lower.hasPrefix(".env.") {
                return true
            }
            if let dot = lower.lastIndex(of: "."), dot > lower.startIndex {
                let ext = String(lower[lower.index(after: dot)...])
                if blockedFileExtensions.contains(ext) {
                    return true
                }
            }
        }
        return false
    }

    public init(backend: any FileBackendProtocol) {
        self.backend = backend
        super.init()
    }

    deinit {
        cancelAllTasks()
    }

    // MARK: - Scope Registration

    @discardableResult
    public nonisolated func registerScope(
        token: String? = nil,
        nodeId: String,
        rootDirectory: String,
        allowDirectoryAccess: Bool,
        explicitGrants: [String: String] = [:]
    ) -> String {
        let resolvedToken = (token ?? UUID().uuidString).lowercased()
        let scope = MountScope(
            token: resolvedToken,
            nodeId: nodeId,
            rootDirectory: rootDirectory,
            allowDirectoryAccess: allowDirectoryAccess,
            explicitGrants: explicitGrants
        )
        stateLock.withLock { $0.scopes[resolvedToken] = scope }
        return resolvedToken
    }

    public nonisolated func unregisterScope(token: String) {
        _ = stateLock.withLock { $0.scopes.removeValue(forKey: token) }
    }

    /// Builds the entry `nya-fs://` URL for an HTML file anchored inside its `rootDirectory` scope.
    public nonisolated static func makeScopedFileURL(token: String, fileName: String) -> URL {
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = token
        comps.path = "/" + fileName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return comps.url ?? URL(string: "\(scheme)://\(token)/index.html")!
    }

    /// Builds a read-only granted asset URL preserving filename + extension for WebKit/AVFoundation.
    public nonisolated static func makeGrantedAssetURL(token: String, grantId: String, fileName: String) -> URL {
        let safeName = fileName.isEmpty ? "asset" : fileName
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = token
        comps.path = "/__grant__/\(grantId)/\(safeName)"
        return comps.url ?? URL(string: "\(scheme)://\(token)/__grant__/\(grantId)/asset")!
    }

    /// Resolves an incoming `nya-fs://` URL against registered scopes with strict directory confinement.
    public nonisolated func resolveURL(_ url: URL) -> ResolvedTarget {
        guard url.scheme?.lowercased() == Self.scheme,
              let token = url.host?.lowercased(),
              let scope = stateLock.withLock({ $0.scopes[token] })
        else {
            return .notFound
        }

        let rawPercentPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path
        let rawPath = rawPercentPath.removingPercentEncoding ?? url.path
        guard !rawPath.contains("\0") else { return .forbidden }

        let hasTrailingSlash = rawPercentPath.hasSuffix("/")
        let segments = rawPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)

        // 1. Explicit static read-only grant (`/__grant__/<grantId>/<filename>`)
        if segments.count >= 2 && segments[0] == "__grant__" {
            let grantId = segments[1]
            guard let targetPath = scope.explicitGrants[grantId],
                  !Self.isSensitivePath(targetPath)
            else {
                return .forbidden
            }
            return .file(nodeId: scope.nodeId, remotePath: targetPath, confinedRoot: nil)
        }

        // 2. Directory-scoped access (HTML preview)
        guard scope.allowDirectoryAccess else {
            return .forbidden
        }

        // Never allow wide same-origin directory reads at `/` or inside sensitive directories.
        let root = scope.rootDirectory
        if root == "/" || Self.isSensitivePath(root) {
            return .forbidden
        }

        // Reject raw traversal attempts explicitly before path normalization.
        let rawSegments = rawPath.split(separator: "/").map(String.init)
        var depth = 0
        for seg in rawSegments {
            if seg == ".." {
                depth -= 1
                if depth < 0 { return .forbidden }
            } else if seg != "." && !seg.isEmpty {
                if Self.isSensitivePath(seg) {
                    return .forbidden
                }
                depth += 1
            }
        }

        var relPath = rawPath
        while relPath.hasPrefix("/") {
            relPath.removeFirst()
        }
        if relPath.isEmpty {
            relPath = "index.html"
        } else if hasTrailingSlash {
            relPath = relPath.hasSuffix("/") ? (relPath + "index.html") : (relPath + "/index.html")
        }

        let resolved: String
        let confinedRoot: String?
        if root == "." {
            resolved = Self.normalizePOSIXPath(relPath)
            guard !resolved.hasPrefix("/"),
                  !resolved.hasPrefix(".."),
                  resolved != "..",
                  resolved != "~",
                  !resolved.hasPrefix("~/")
            else {
                return .forbidden
            }
            confinedRoot = "."
        } else {
            let rootPrefix = root + "/"
            let combined = root + "/" + relPath
            resolved = Self.normalizePOSIXPath(combined)
            guard resolved == root || resolved.hasPrefix(rootPrefix) else {
                return .forbidden
            }
            confinedRoot = root
        }

        guard !Self.isSensitivePath(resolved) else {
            return .forbidden
        }
        return .file(nodeId: scope.nodeId, remotePath: resolved, confinedRoot: confinedRoot)
    }

    /// Pure lexical POSIX path normalizer that preserves remote `~` prefixes without touching local CWD.
    public nonisolated static func normalizePOSIXPath(_ raw: String) -> String {
        let isAbsolute = raw.hasPrefix("/")
        let isTilde = raw == "~" || raw.hasPrefix("~/")
        let body: String
        if isTilde {
            body = raw.count > 2 ? String(raw.dropFirst(2)) : ""
        } else {
            body = raw
        }

        var stack: [String] = []
        for seg in body.split(separator: "/", omittingEmptySubsequences: true) {
            if seg == "." { continue }
            if seg == ".." {
                if !stack.isEmpty {
                    stack.removeLast()
                }
            } else {
                stack.append(String(seg))
            }
        }

        if isTilde {
            return stack.isEmpty ? "~" : "~/" + stack.joined(separator: "/")
        }
        if isAbsolute {
            return "/" + stack.joined(separator: "/")
        }
        return stack.isEmpty ? "." : stack.joined(separator: "/")
    }

    /// Flushes cached byte-range chunks (e.g. on manual Reload) without dropping registered scopes.
    public nonisolated func clearRangeCaches() {
        let caches: [RemoteByteRangeCache] = stateLock.withLock { st in
            let all = Array(st.rangeCaches.values)
            st.rangeCaches.removeAll()
            st.rangeCacheLRU.removeAll()
            return all
        }
        for cache in caches {
            cache.invalidate()
        }
    }

    /// Cancels in-flight tasks belonging to an old scope (cleanly failing them on `@MainActor` so
    /// a warm reused WebView never holds zombie requests).
    @MainActor
    public func cancelTasks(forScopeToken scopeToken: String) {
        let boxes: [TaskBox] = stateLock.withLock { st in
            var matched: [TaskBox] = []
            for (key, box) in st.activeTasks where box.scopeToken == scopeToken {
                if !box.isStopped {
                    box.isStopped = true
                    matched.append(box)
                }
                st.activeTasks.removeValue(forKey: key)
            }
            return matched
        }
        for box in boxes {
            box.work?.cancel()
            box.task.didFailWithError(URLError(.cancelled))
        }
    }

    /// Cancels every in-flight scheme task and flushes active byte-range stream caches.
    public nonisolated func cancelAllTasks() {
        let (boxes, caches): ([TaskBox], [RemoteByteRangeCache]) = stateLock.withLock { st in
            let allBoxes = Array(st.activeTasks.values)
            for box in allBoxes {
                box.isStopped = true
            }
            st.activeTasks.removeAll()
            let allCaches = Array(st.rangeCaches.values)
            st.rangeCaches.removeAll()
            st.rangeCacheLRU.removeAll()
            return (allBoxes, allCaches)
        }
        for box in boxes {
            box.work?.cancel()
        }
        for cache in caches {
            cache.invalidate()
        }
    }

    // MARK: - WKURLSchemeHandler

    public func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }

        let target = resolveURL(url)
        switch target {
        case .forbidden:
            respondErrorStatus(urlSchemeTask, url: url, statusCode: 403, message: "Access denied outside preview scope")
            return
        case .notFound:
            respondErrorStatus(urlSchemeTask, url: url, statusCode: 404, message: "Not found")
            return
        case .file(let nodeId, let remotePath, let confinedRoot):
            let key = ObjectIdentifier(urlSchemeTask as AnyObject)
            let token = url.host?.lowercased() ?? ""
            let box = TaskBox(task: urlSchemeTask, scopeToken: token)
            let rangeHeader = urlSchemeTask.request.value(forHTTPHeaderField: "Range")

            // Register box BEFORE launching async work to prevent fast-completion map leak races.
            stateLock.withLock { $0.activeTasks[key] = box }

            let work = Task { [weak self] in
                guard let self else { return }
                await self.serveFile(
                    box: box,
                    key: key,
                    url: url,
                    nodeId: nodeId,
                    remotePath: remotePath,
                    confinedRoot: confinedRoot,
                    rangeHeader: rangeHeader
                )
            }
            let alreadyStopped: Bool = stateLock.withLock { st in
                if box.isStopped {
                    st.activeTasks.removeValue(forKey: key)
                    return true
                }
                box.work = work
                return false
            }
            if alreadyStopped {
                work.cancel()
            }
        }
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask as AnyObject)
        let box = stateLock.withLock { st -> TaskBox? in
            guard let found = st.activeTasks.removeValue(forKey: key) else { return nil }
            found.isStopped = true
            return found
        }
        box?.work?.cancel()
    }

    // MARK: - Async Serving Pipeline

    private nonisolated func serveFile(
        box: TaskBox,
        key: ObjectIdentifier,
        url: URL,
        nodeId: String,
        remotePath: String,
        confinedRoot: String?,
        rangeHeader: String?
    ) async {
        defer {
            _ = stateLock.withLock { $0.activeTasks.removeValue(forKey: key) }
        }

        let mime = PreviewMIMEType.mimeType(for: remotePath)

        do {
            if let rangeHeader {
                try await serveRangeRequest(
                    box: box,
                    url: url,
                    nodeId: nodeId,
                    remotePath: remotePath,
                    confinedRoot: confinedRoot,
                    mime: mime,
                    rangeHeader: rangeHeader
                )
            } else {
                try await serveFullRequest(
                    box: box,
                    url: url,
                    nodeId: nodeId,
                    remotePath: remotePath,
                    confinedRoot: confinedRoot,
                    mime: mime
                )
            }
        } catch is CancellationError {
            return
        } catch {
            let status: Int
            let msg = error.localizedDescription
            if case FileInfraError.fileNotFound = error {
                status = 404
            } else if msg.lowercased().contains("not found") || msg.lowercased().contains("no such file") {
                status = 404
            } else if msg.lowercased().contains("escapes confined root") || msg.lowercased().contains("permission denied") {
                status = 403
            } else {
                status = 500
            }
            await deliverErrorOnMain(box: box, url: url, statusCode: status, message: msg, error: error)
        }
    }

    /// Streams HTTP 206 Partial Content chunk-by-chunk (O(512 KB) memory even for bounded full-file ranges).
    private nonisolated func serveRangeRequest(
        box: TaskBox,
        url: URL,
        nodeId: String,
        remotePath: String,
        confinedRoot: String?,
        mime: String,
        rangeHeader: String
    ) async throws {
        let cache = rangeCache(for: nodeId, remotePath: remotePath, confinedRoot: confinedRoot)
        let totalSize = try await cache.resolveTotalSize()
        try Task.checkCancellation()

        switch ByteRangeParser.parse(header: rangeHeader, totalSize: totalSize) {
        case .unsatisfiable:
            let headers = [
                "Content-Range": "bytes */\(totalSize)",
                "Accept-Ranges": "bytes",
                "X-Content-Type-Options": "nosniff",
                "Referrer-Policy": "no-referrer",
            ]
            let resp = HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/1.1", headerFields: headers)!
            await finishWithResponse(box: box, response: resp, body: nil)

        case .invalid:
            try await serveFullRequest(
                box: box,
                url: url,
                nodeId: nodeId,
                remotePath: remotePath,
                confinedRoot: confinedRoot,
                mime: mime
            )

        case .valid(let range):
            let chunkSize = cache.chunkSize
            let firstBlockIdx = range.start / chunkSize
            let firstBlockStart = firstBlockIdx * chunkSize
            let firstBlock = try await cache.fetchAlignedBlock(blockIndex: firstBlockIdx)
            try Task.checkCancellation()

            let resolvedTotal = max(totalSize, cache.cachedTotalSize)
            let offsetInFirst = Int(range.start - firstBlockStart)
            guard resolvedTotal > 0, range.start < resolvedTotal, offsetInFirst < firstBlock.count else {
                let headers = [
                    "Content-Range": "bytes */\(resolvedTotal)",
                    "Accept-Ranges": "bytes",
                    "X-Content-Type-Options": "nosniff",
                    "Referrer-Policy": "no-referrer",
                ]
                let resp = HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/1.1", headerFields: headers)!
                await finishWithResponse(box: box, response: resp, body: nil)
                return
            }

            let clampedEnd = min(range.endInclusive, resolvedTotal - 1)
            let expectedLength = (clampedEnd - range.start) + 1
            let endExclusive = clampedEnd + 1
            let firstTake = Int(min(endExclusive - range.start, UInt64(firstBlock.count - offsetInFirst)))
            let firstSlice = Data(firstBlock[offsetInFirst..<(offsetInFirst + firstTake)])

            let headers: [String: String] = [
                "Content-Type": mime,
                "Content-Range": "bytes \(range.start)-\(clampedEnd)/\(resolvedTotal)",
                "Content-Length": "\(expectedLength)",
                "Accept-Ranges": "bytes",
                "Cache-Control": "no-store",
                "Content-Security-Policy": Self.htmlPreviewCSP,
                "X-Content-Type-Options": "nosniff",
                "Referrer-Policy": "no-referrer",
            ]
            let resp = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: headers)!

            var cursor = range.start + UInt64(firstTake)
            if cursor >= endExclusive {
                await finishWithResponse(box: box, response: resp, body: firstSlice)
                return
            }

            let headerSent = await sendResponseAndInitialData(box: box, response: resp, data: firstSlice)
            guard headerSent else { return }

            while cursor < endExclusive {
                try Task.checkCancellation()
                let blockIdx = cursor / chunkSize
                let blockStart = blockIdx * chunkSize
                let block = try await cache.fetchAlignedBlock(blockIndex: blockIdx)
                try Task.checkCancellation()

                let offsetInBlock = Int(cursor - blockStart)
                guard offsetInBlock < block.count else {
                    // Remote file truncated mid-stream; fail cleanly instead of mismatching Content-Length.
                    throw URLError(.networkConnectionLost)
                }
                let take = Int(min(endExclusive - cursor, UInt64(block.count - offsetInBlock)))
                guard take > 0 else {
                    throw URLError(.networkConnectionLost)
                }
                let slice = Data(block[offsetInBlock..<(offsetInBlock + take)])
                let ok = await deliverDataOnMain(box: box, data: slice)
                guard ok else { return }
                cursor += UInt64(take)
            }

            await finishStreamOnMain(box: box)
        }
    }

    private nonisolated func serveFullRequest(
        box: TaskBox,
        url: URL,
        nodeId: String,
        remotePath: String,
        confinedRoot: String?,
        mime: String
    ) async throws {
        let first = try await backend.readFileRange(
            nodeId: nodeId,
            path: remotePath,
            offset: 0,
            length: Self.readChunkSize,
            confinedRoot: confinedRoot
        )
        try Task.checkCancellation()

        if first.totalSize > Self.maxFullDownloadBytes {
            await deliverErrorOnMain(
                box: box,
                url: url,
                statusCode: 413,
                message: "Resource exceeds inline preview limit",
                error: URLError(.dataLengthExceedsMaximum)
            )
            return
        }

        let headers: [String: String] = [
            "Content-Type": mime,
            "Content-Length": "\(first.totalSize)",
            "Accept-Ranges": "bytes",
            "Cache-Control": "no-store",
            "Content-Security-Policy": Self.htmlPreviewCSP,
            "X-Content-Type-Options": "nosniff",
            "Referrer-Policy": "no-referrer",
        ]
        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!

        if first.eof && UInt64(first.data.count) == first.totalSize {
            await finishWithResponse(box: box, response: resp, body: first.data)
            return
        }

        guard await sendResponseAndInitialData(box: box, response: resp, data: first.data) else {
            return
        }

        var offset = UInt64(first.data.count)
        let total = first.totalSize
        while offset < total {
            try Task.checkCancellation()
            let chunk = try await backend.readFileRange(
                nodeId: nodeId,
                path: remotePath,
                offset: offset,
                length: Self.readChunkSize,
                confinedRoot: confinedRoot
            )
            try Task.checkCancellation()
            if chunk.data.isEmpty {
                throw URLError(.networkConnectionLost)
            }
            let remaining = total - offset
            let slice = UInt64(chunk.data.count) > remaining
                ? Data(chunk.data.prefix(Int(remaining)))
                : chunk.data
            guard await deliverDataOnMain(box: box, data: slice) else { return }
            offset += UInt64(slice.count)
            if chunk.eof && offset < total {
                throw URLError(.networkConnectionLost)
            }
        }

        await finishStreamOnMain(box: box)
    }

    private nonisolated func rangeCache(
        for nodeId: String,
        remotePath: String,
        confinedRoot: String?
    ) -> RemoteByteRangeCache {
        let key = "\(nodeId)::\(confinedRoot ?? "")::\(remotePath)"
        return stateLock.withLock { st in
            if let existing = st.rangeCaches[key] {
                if let idx = st.rangeCacheLRU.firstIndex(of: key) {
                    st.rangeCacheLRU.remove(at: idx)
                    st.rangeCacheLRU.append(key)
                }
                return existing
            }
            let created = RemoteByteRangeCache(
                backend: backend,
                nodeId: nodeId,
                remotePath: remotePath,
                confinedRoot: confinedRoot,
                chunkSize: 512 * 1024,
                maxCachedChunks: Self.maxCachedChunksPerFile
            )
            st.rangeCaches[key] = created
            st.rangeCacheLRU.append(key)
            while st.rangeCacheLRU.count > Self.maxRangeCaches {
                let evictedKey = st.rangeCacheLRU.removeFirst()
                st.rangeCaches.removeValue(forKey: evictedKey)?.invalidate()
            }
            return created
        }
    }

    // MARK: - Main-Thread Delivery Helpers (Single-Response Contract Enforced)

    private nonisolated func sendResponseAndInitialData(
        box: TaskBox,
        response: HTTPURLResponse,
        data: Data
    ) async -> Bool {
        await MainActor.run {
            let canSend: Bool = stateLock.withLock { _ in
                guard !box.isStopped && !box.hasSentResponse else { return false }
                box.hasSentResponse = true
                return true
            }
            guard canSend else { return false }
            box.task.didReceive(response)
            if !data.isEmpty {
                box.task.didReceive(data)
            }
            return true
        }
    }

    private nonisolated func finishWithResponse(
        box: TaskBox,
        response: HTTPURLResponse,
        body: Data?
    ) async {
        await MainActor.run {
            let canSend: Bool = stateLock.withLock { _ in
                guard !box.isStopped && !box.hasSentResponse else { return false }
                box.hasSentResponse = true
                box.isStopped = true
                return true
            }
            guard canSend else { return }
            box.task.didReceive(response)
            if let body, !body.isEmpty {
                box.task.didReceive(body)
            }
            box.task.didFinish()
        }
    }

    private nonisolated func deliverDataOnMain(box: TaskBox, data: Data) async -> Bool {
        await MainActor.run {
            let active = stateLock.withLock { _ in !box.isStopped }
            guard active else { return false }
            if !data.isEmpty {
                box.task.didReceive(data)
            }
            return true
        }
    }

    private nonisolated func finishStreamOnMain(box: TaskBox) async {
        await MainActor.run {
            let active: Bool = stateLock.withLock { _ in
                guard !box.isStopped else { return false }
                box.isStopped = true
                return true
            }
            guard active else { return }
            box.task.didFinish()
        }
    }

    private nonisolated func deliverErrorOnMain(
        box: TaskBox,
        url: URL,
        statusCode: Int,
        message: String,
        error: Error
    ) async {
        await MainActor.run {
            enum Action { case ignore, failStream, sendStatus }
            let action: Action = stateLock.withLock { _ in
                guard !box.isStopped else { return .ignore }
                box.isStopped = true
                if box.hasSentResponse {
                    return .failStream
                }
                box.hasSentResponse = true
                return .sendStatus
            }
            switch action {
            case .ignore:
                return
            case .failStream:
                // Response headers were already delivered; never send a second HTTPURLResponse!
                box.task.didFailWithError(error)
            case .sendStatus:
                self.respondErrorStatus(box.task, url: url, statusCode: statusCode, message: message)
            }
        }
    }

    @MainActor
    private func respondErrorStatus(
        _ task: any WKURLSchemeTask,
        url: URL,
        statusCode: Int,
        message: String
    ) {
        let body = Data(message.utf8)
        let resp = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": "text/plain; charset=utf-8",
                "Content-Length": "\(body.count)",
            ]
        )!
        task.didReceive(resp)
        task.didReceive(body)
        task.didFinish()
    }
}

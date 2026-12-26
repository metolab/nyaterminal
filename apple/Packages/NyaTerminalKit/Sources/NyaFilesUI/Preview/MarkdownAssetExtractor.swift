import Foundation

/// Single-pass, UTF-8 streaming scanner that extracts safe relative media references from Markdown
/// (standard image links, reference definitions, and raw HTML `src` / `poster` / `srcset`)
/// while skipping fenced code blocks and inline backtick code spans, and mints scoped, read-only
/// `nya-fs://` asset grants for `RemoteFileSchemeHandler`.
public enum MarkdownAssetExtractor {
    public struct ExtractionResult: Equatable, Sendable {
        /// Maps `grantId -> resolvedRemotePath` for `RemoteFileSchemeHandler.MountScope.explicitGrants`.
        public let grants: [String: String]
        /// Maps raw reference strings (as written in Markdown/HTML) -> `nya-fs://<token>/__grant__/<id>/<name>`.
        public let assetMap: [String: String]
        /// Maps `nya-fs://...` granted URL -> `resolvedRemotePath` so native actions (e.g. Copy Image) can resolve back.
        public let grantedURLToRemotePath: [String: String]
    }

    /// Strict media-only extension allowlist for automatic Markdown asset grants so untrusted
    /// Markdown can never trigger reads of arbitrary non-media files (e.g. `.env`, `id_rsa`, `/etc/passwd`).
    public static let allowedMediaExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "avif", "bmp", "ico", "svg", "jp2", "jxl", "tif", "tiff",
        "mp4", "m4v", "mov", "webm", "ogv", "mkv", "avi", "3gp",
        "mp3", "m4a", "wav", "aac", "ogg", "opus", "flac", "aif", "aiff", "caf",
        "vtt", "srt",
    ]

    /// Hard ceiling on total grants per document to prevent memory/RPC amplification from malicious Markdown.
    public static let maxGrantsPerDocument: Int = 512

    /// Scans `markdown` (skipping fenced code blocks and inline code spans) in O(N) time and
    /// creates read-only grants for safe media paths referenced relative to `documentDirectory`.
    /// By default, absolute (`/`) and tilde (`~/`) paths are blocked unless explicitly enabled.
    public static func extract(
        markdown: String,
        documentDirectory: String,
        scopeToken: String,
        allowAbsoluteAndTildePaths: Bool = false
    ) -> ExtractionResult {
        let stripped = stripCodeBlocksAndSpans(markdown)
        var rawRefs: [(raw: String, decoded: String)] = []

        // 1. Markdown image destination: `![alt](dest)` including `<path with spaces>` & escaped chars
        for raw in extractMarkdownImageDestinations(from: stripped) {
            rawRefs.append((raw, unescapeMarkdownDestination(raw)))
        }

        // 2. Reference-style link/image definitions: `[ref]: dest`
        for raw in extractReferenceDefinitions(from: stripped) {
            rawRefs.append((raw, unescapeMarkdownDestination(raw)))
        }

        // 3. Raw HTML `src="..."`, `poster="..."`, `srcset="..."` (decoding HTML entities like `&amp;`)
        for raw in extractHTMLMediaAttributes(from: stripped) {
            rawRefs.append((raw, decodeBasicHTMLEntities(raw)))
        }

        var grants: [String: String] = [:]
        var assetMap: [String: String] = [:]
        var grantedURLToRemotePath: [String: String] = [:]
        var pathToGrantURL: [String: String] = [:]
        var nextId = 1

        for entry in rawRefs {
            let trimmed = entry.decoded.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !hasExplicitURISchemeOrFragment(trimmed) else { continue }
            guard let resolved = resolveRemotePath(
                trimmed,
                documentDirectory: documentDirectory,
                allowAbsoluteAndTildePaths: allowAbsoluteAndTildePaths
            ) else { continue }

            // Enforce media extension allowlist + sensitive-path denylist on every auto-granted asset!
            guard isAllowedMediaAssetPath(resolved) else { continue }

            let grantURLString: String
            if let existing = pathToGrantURL[resolved] {
                grantURLString = existing
            } else {
                guard grants.count < maxGrantsPerDocument else { continue }
                let grantId = "g\(nextId)"
                nextId += 1
                grants[grantId] = resolved
                let fileName = PreviewItem.lexicalLastPathComponent(of: resolved)
                let urlStr = RemoteFileSchemeHandler.makeGrantedAssetURL(
                    token: scopeToken,
                    grantId: grantId,
                    fileName: fileName.isEmpty ? "asset" : fileName
                ).absoluteString
                pathToGrantURL[resolved] = urlStr
                grantedURLToRemotePath[urlStr] = resolved
                grantURLString = urlStr
            }

            // Record raw, decoded, bare, and percent-decoded variants for resilient JS lookup.
            let rawTrimmed = entry.raw.trimmingCharacters(in: .whitespacesAndNewlines)
            for variant in [rawTrimmed, trimmed] where !variant.isEmpty {
                assetMap[variant] = grantURLString
                let bare = stripQueryAndFragment(variant)
                if !bare.isEmpty {
                    assetMap[bare] = grantURLString
                    if let pctDecoded = bare.removingPercentEncoding, !pctDecoded.isEmpty {
                        assetMap[pctDecoded] = grantURLString
                    }
                }
            }
        }

        return ExtractionResult(
            grants: grants,
            assetMap: assetMap,
            grantedURLToRemotePath: grantedURLToRemotePath
        )
    }

    public static func isAllowedMediaAssetPath(_ remotePath: String) -> Bool {
        if RemoteFileSchemeHandler.isSensitivePath(remotePath) {
            return false
        }
        // Block device/proc/sys pseudo-filesystems (e.g. `/dev/zero`, `/proc/self/...`).
        if remotePath.hasPrefix("/dev/") || remotePath == "/dev"
            || remotePath.hasPrefix("/proc/") || remotePath == "/proc"
            || remotePath.hasPrefix("/sys/") || remotePath == "/sys" {
            return false
        }
        let fileName = PreviewItem.lexicalLastPathComponent(of: remotePath)
        let ext = (fileName as NSString).pathExtension.lowercased()
        return !ext.isEmpty && allowedMediaExtensions.contains(ext)
    }

    public static func resolveRemotePath(
        _ rawRef: String,
        documentDirectory: String,
        allowAbsoluteAndTildePaths: Bool = true
    ) -> String? {
        let trimmed = rawRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !hasExplicitURISchemeOrFragment(trimmed) else { return nil }

        let bare = stripQueryAndFragment(trimmed).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bare.isEmpty else { return nil }
        let unescaped = bare.removingPercentEncoding ?? bare
        guard !unescaped.contains("\0") else { return nil }

        if unescaped.hasPrefix("~/") || unescaped == "~" {
            guard allowAbsoluteAndTildePaths else { return nil }
            return RemoteFileSchemeHandler.normalizePOSIXPath(unescaped)
        }
        if unescaped.hasPrefix("/") {
            guard allowAbsoluteAndTildePaths else { return nil }
            return RemoteFileSchemeHandler.normalizePOSIXPath(unescaped)
        }
        let baseDir = documentDirectory.isEmpty ? "/" : RemoteFileSchemeHandler.normalizePOSIXPath(documentDirectory)
        let combined: String
        if baseDir == "/" {
            combined = "/" + unescaped
        } else if baseDir == "." {
            combined = unescaped
        } else {
            combined = baseDir + "/" + unescaped
        }
        return RemoteFileSchemeHandler.normalizePOSIXPath(combined)
    }

    /// Returns `true` for fragments (`#...`), protocol-relative (`//...`), or any explicit URI scheme (`http:`, `tel:`, `data:`, etc.).
    public static func hasExplicitURISchemeOrFragment(_ raw: String) -> Bool {
        if raw.hasPrefix("#") || raw.hasPrefix("//") { return true }
        // RFC 3986 scheme: ALPHA *( ALPHA / DIGIT / "+" / "-" / "." ) ":"
        guard let colonIdx = raw.firstIndex(of: ":"), colonIdx > raw.startIndex else { return false }
        let prefix = raw[..<colonIdx]
        guard let first = prefix.first, first.isASCII && first.isLetter else { return false }
        return prefix.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "+" || ch == "-" || ch == ".")
        }
    }

    private static func stripQueryAndFragment(_ raw: String) -> String {
        var s = raw
        if let hash = s.firstIndex(of: "#") {
            s = String(s[..<hash])
        }
        if let q = s.firstIndex(of: "?") {
            s = String(s[..<q])
        }
        return s
    }

    private static func unescapeMarkdownDestination(_ raw: String) -> String {
        guard raw.contains("\\") else { return raw }
        var out = ""
        out.reserveCapacity(raw.count)
        var it = raw.makeIterator()
        while let ch = it.next() {
            if ch == "\\", let next = it.next() {
                if next.isASCII && (next.isPunctuation || next.isSymbol || next == " ") {
                    out.append(next)
                } else {
                    out.append("\\")
                    out.append(next)
                }
            } else {
                out.append(ch)
            }
        }
        return out
    }

    private static func decodeBasicHTMLEntities(_ raw: String) -> String {
        guard raw.contains("&") else { return raw }
        return raw
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }

    /// Single-pass O(N) UTF-8 stripper removing both fenced code blocks (```` ``` ```` / `~~~`)
    /// and inline backtick code spans (`` `...` ``) without allocating intermediate `[String]` arrays.
    private static func stripCodeBlocksAndSpans(_ markdown: String) -> String {
        let result: String? = markdown.utf8.withContiguousStorageIfAvailable { buf in
            stripCodeBlocksAndSpansUTF8(buf)
        }
        if let result { return result }
        let copy = Array(markdown.utf8)
        return copy.withUnsafeBufferPointer { stripCodeBlocksAndSpansUTF8($0) }
    }

    private static func stripCodeBlocksAndSpansUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> String {
        let n = bytes.count
        var out: [UInt8] = []
        out.reserveCapacity(n)

        var fenceByte: UInt8 = 0
        var fenceLen = 0
        var i = 0

        while i < n {
            // Find end of current line
            var lineEnd = i
            while lineEnd < n && bytes[lineEnd] != 0x0A {
                lineEnd += 1
            }
            var contentEnd = lineEnd
            if contentEnd > i && bytes[contentEnd - 1] == 0x0D {
                contentEnd -= 1
            }

            // Trim leading spaces/tabs for fence check
            var trimStart = i
            while trimStart < contentEnd && (bytes[trimStart] == 0x20 || bytes[trimStart] == 0x09) {
                trimStart += 1
            }
            var trimEnd = contentEnd
            while trimEnd > trimStart && (bytes[trimEnd - 1] == 0x20 || bytes[trimEnd - 1] == 0x09) {
                trimEnd -= 1
            }

            if fenceByte != 0 {
                var allFence = (trimEnd - trimStart) >= fenceLen
                if allFence {
                    var p = trimStart
                    while p < trimEnd {
                        if bytes[p] != fenceByte { allFence = false; break }
                        p += 1
                    }
                }
                if allFence {
                    fenceByte = 0
                    fenceLen = 0
                }
                i = (lineEnd < n) ? (lineEnd + 1) : n
                continue
            }

            if trimStart < trimEnd && (bytes[trimStart] == 0x60 /* ` */ || bytes[trimStart] == 0x7E /* ~ */) {
                let first = bytes[trimStart]
                var count = 0
                var p = trimStart
                while p < trimEnd && bytes[p] == first {
                    count += 1
                    p += 1
                }
                if count >= 3 {
                    var hasInfoBacktick = false
                    if first == 0x60 {
                        var q = p
                        while q < trimEnd {
                            if bytes[q] == 0x60 { hasInfoBacktick = true; break }
                            q += 1
                        }
                    }
                    if !hasInfoBacktick {
                        fenceByte = first
                        fenceLen = count
                        i = (lineEnd < n) ? (lineEnd + 1) : n
                        continue
                    }
                }
            }

            // Strip inline backtick code spans on this line in O(lineLen)
            var p = i
            var noClosingSingleBacktick = false
            while p < contentEnd {
                if bytes[p] == 0x5C /* \ */ && p + 1 < contentEnd {
                    out.append(bytes[p])
                    out.append(bytes[p + 1])
                    p += 2
                    continue
                }
                if bytes[p] == 0x60 /* ` */ {
                    var tickCount = 0
                    var q = p
                    while q < contentEnd && bytes[q] == 0x60 {
                        tickCount += 1
                        q += 1
                    }
                    if tickCount == 1 && noClosingSingleBacktick {
                        out.append(0x60)
                        p = q
                        continue
                    }
                    // Scan for matching closing run of exact length `tickCount`
                    var scan = q
                    var matchedEnd = -1
                    while scan < contentEnd {
                        if bytes[scan] == 0x60 {
                            var run = 0
                            while scan + run < contentEnd && bytes[scan + run] == 0x60 {
                                run += 1
                            }
                            if run == tickCount {
                                matchedEnd = scan + run
                                break
                            }
                            scan += run
                        } else {
                            scan += 1
                        }
                    }
                    if matchedEnd >= 0 {
                        out.append(0x20)
                        p = matchedEnd
                        continue
                    } else if tickCount == 1 {
                        noClosingSingleBacktick = true
                    }
                    // Unmatched backticks: emit literally
                    while p < q {
                        out.append(bytes[p])
                        p += 1
                    }
                    continue
                }
                out.append(bytes[p])
                p += 1
            }
            if lineEnd < n {
                out.append(0x0A)
            }
            i = (lineEnd < n) ? (lineEnd + 1) : n
        }

        return String(decoding: out, as: UTF8.self)
    }

    /// Single-pass O(N) UTF-8 scanner for `![alt](dest)` image links (zero `Array(text)` 16x inflation,
    /// zero O(N²) rescan on unclosed `![` brackets).
    private static func extractMarkdownImageDestinations(from text: String) -> [String] {
        if let fast = text.utf8.withContiguousStorageIfAvailable({ extractMarkdownImageDestinationsUTF8($0) }) {
            return fast
        }
        let copy = Array(text.utf8)
        return copy.withUnsafeBufferPointer { extractMarkdownImageDestinationsUTF8($0) }
    }

    private static func extractMarkdownImageDestinationsUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> [String] {
        var results: [String] = []
        let n = bytes.count
        var i = 0
        // Cap alt-text scan length per `![` so pathological unclosed `![![![...` never degrades to O(N²).
        let maxAltScanBytes = 2048

        while i + 3 < n {
            if bytes[i] == 0x21 /* ! */ && bytes[i + 1] == 0x5B /* [ */ {
                var depth = 1
                var j = i + 2
                let limit = min(n, j + maxAltScanBytes)
                var hitBlankLine = false
                while j < limit && depth > 0 {
                    let b = bytes[j]
                    if b == 0x5C /* \ */ {
                        j = min(j + 2, n)
                        continue
                    }
                    if b == 0x0A && j + 1 < n && bytes[j + 1] == 0x0A {
                        hitBlankLine = true
                        break
                    }
                    if b == 0x5B { depth += 1 }
                    else if b == 0x5D { depth -= 1 }
                    j += 1
                }
                if !hitBlankLine && depth == 0 && j < n && bytes[j] == 0x28 /* ( */ {
                    var k = j + 1
                    while k < n && (bytes[k] == 0x20 || bytes[k] == 0x09) { k += 1 }
                    if k < n && bytes[k] == 0x3C /* < */ {
                        let start = k + 1
                        var end = start
                        while end < n && bytes[end] != 0x3E /* > */ && bytes[end] != 0x0A {
                            if bytes[end] == 0x5C {
                                end = min(end + 2, n)
                                continue
                            }
                            end += 1
                        }
                        if end < n && bytes[end] == 0x3E {
                            if end > start {
                                results.append(String(decoding: bytes[start..<end], as: UTF8.self))
                            }
                            i = end + 1
                            continue
                        }
                    } else {
                        let start = k
                        var parenDepth = 0
                        var end = start
                        while end < n {
                            let c = bytes[end]
                            if c == 0x5C {
                                end = min(end + 2, n)
                                continue
                            }
                            if c == 0x28 {
                                parenDepth += 1
                            } else if c == 0x29 {
                                if parenDepth == 0 { break }
                                parenDepth -= 1
                            } else if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D {
                                break
                            }
                            end += 1
                        }
                        let clampedEnd = min(end, n)
                        if clampedEnd > start {
                            results.append(String(decoding: bytes[start..<clampedEnd], as: UTF8.self))
                        }
                        i = max(i + 2, clampedEnd)
                        continue
                    }
                }
                i += 2
                continue
            }
            i += 1
        }
        return results
    }

    private static let refDefRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^[ \t]{0,3}\[[^\]]+\]:[ \t]*(?:<([^>\n]+)>|([^\s\n]+))"#,
        options: [.anchorsMatchLines]
    )

    private static func extractReferenceDefinitions(from text: String) -> [String] {
        guard let regex = refDefRegex else { return [] }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var results: [String] = []
        results.reserveCapacity(matches.count)
        for m in matches {
            if m.range(at: 1).location != NSNotFound {
                results.append(ns.substring(with: m.range(at: 1)))
            } else if m.range(at: 2).location != NSNotFound {
                results.append(ns.substring(with: m.range(at: 2)))
            }
        }
        return results
    }

    private static let htmlMediaAttrRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\b(src|poster|srcset)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))"#,
        options: [.caseInsensitive]
    )

    private static func extractHTMLMediaAttributes(from text: String) -> [String] {
        guard let attrRegex = htmlMediaAttrRegex else { return [] }
        let ns = text as NSString
        let matches = attrRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var results: [String] = []
        results.reserveCapacity(matches.count)
        for m in matches {
            let attrName = ns.substring(with: m.range(at: 1)).lowercased()
            let rawVal: String
            if m.range(at: 2).location != NSNotFound {
                rawVal = ns.substring(with: m.range(at: 2))
            } else if m.range(at: 3).location != NSNotFound {
                rawVal = ns.substring(with: m.range(at: 3))
            } else if m.range(at: 4).location != NSNotFound {
                rawVal = ns.substring(with: m.range(at: 4))
            } else {
                continue
            }

            if attrName == "srcset" {
                for candidate in rawVal.split(separator: ",") {
                    let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let firstToken = trimmed.split(whereSeparator: { $0.isWhitespace }).first {
                        results.append(String(firstToken))
                    }
                }
            } else {
                results.append(rawVal)
            }
        }
        return results
    }
}

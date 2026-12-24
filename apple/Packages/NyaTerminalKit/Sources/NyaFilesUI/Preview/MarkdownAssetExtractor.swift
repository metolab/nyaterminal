import Foundation

/// Static scanner that extracts local/relative/parent/absolute media references from Markdown
/// (standard image links, reference definitions, and raw HTML `src` / `poster` / `srcset`)
/// and mints scoped, read-only `nya-fs://` asset grants for `RemoteFileSchemeHandler`.
public enum MarkdownAssetExtractor {
    public struct ExtractionResult: Equatable, Sendable {
        /// Maps `grantId -> resolvedRemotePath` for `RemoteFileSchemeHandler.MountScope.explicitGrants`.
        public let grants: [String: String]
        /// Maps raw reference strings (as written in Markdown/HTML) -> `nya-fs://<token>/__grant__/<id>/<name>`.
        public let assetMap: [String: String]
        /// Maps `nya-fs://...` granted URL -> `resolvedRemotePath` so native actions (e.g. Copy Image) can resolve back.
        public let grantedURLToRemotePath: [String: String]
    }

    /// Scans `markdown` (skipping fenced code blocks) and creates read-only grants for all local/remote-host
    /// media paths referenced relative to `documentDirectory`.
    public static func extract(
        markdown: String,
        documentDirectory: String,
        scopeToken: String
    ) -> ExtractionResult {
        let stripped = stripFencedCodeBlocks(markdown)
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
            guard let resolved = resolveRemotePath(trimmed, documentDirectory: documentDirectory) else { continue }

            let grantURLString: String
            if let existing = pathToGrantURL[resolved] {
                grantURLString = existing
            } else {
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

    public static func resolveRemotePath(_ rawRef: String, documentDirectory: String) -> String? {
        let trimmed = rawRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !hasExplicitURISchemeOrFragment(trimmed) else { return nil }

        let bare = stripQueryAndFragment(trimmed).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bare.isEmpty else { return nil }
        let unescaped = bare.removingPercentEncoding ?? bare
        guard !unescaped.contains("\0") else { return nil }

        if unescaped.hasPrefix("~/") || unescaped == "~" {
            return RemoteFileSchemeHandler.normalizePOSIXPath(unescaped)
        }
        if unescaped.hasPrefix("/") {
            return RemoteFileSchemeHandler.normalizePOSIXPath(unescaped)
        }
        let baseDir = documentDirectory.isEmpty ? "/" : RemoteFileSchemeHandler.normalizePOSIXPath(documentDirectory)
        let combined = baseDir == "/" ? ("/" + unescaped) : (baseDir + "/" + unescaped)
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

    private static func stripFencedCodeBlocks(_ markdown: String) -> String {
        let lines = markdown.components(separatedBy: .newlines)
        var out: [String] = []
        out.reserveCapacity(lines.count)
        var fenceChar: Character?
        var fenceLen = 0

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let active = fenceChar {
                if trimmed.count >= fenceLen && trimmed.allSatisfy({ $0 == active }) {
                    fenceChar = nil
                    fenceLen = 0
                }
                continue
            }
            if let first = trimmed.first, first == "`" || first == "~" {
                var count = 0
                for ch in trimmed {
                    if ch == first { count += 1 } else { break }
                }
                if count >= 3 {
                    let rest = trimmed.dropFirst(count)
                    if !(first == "`" && rest.contains("`")) {
                        fenceChar = first
                        fenceLen = count
                        continue
                    }
                }
            }
            out.append(line)
        }
        return out.joined(separator: "\n")
    }

    private static func extractMarkdownImageDestinations(from text: String) -> [String] {
        var results: [String] = []
        let chars = Array(text)
        let n = chars.count
        var i = 0

        while i < n - 3 {
            if chars[i] == "!" && chars[i + 1] == "[" {
                var depth = 1
                var j = i + 2
                while j < n && depth > 0 {
                    if chars[j] == "\\" {
                        j = min(j + 2, n)
                        continue
                    }
                    if chars[j] == "[" { depth += 1 }
                    else if chars[j] == "]" { depth -= 1 }
                    j += 1
                }
                if depth == 0 && j < n && chars[j] == "(" {
                    var k = j + 1
                    while k < n && (chars[k] == " " || chars[k] == "\t") { k += 1 }
                    if k < n && chars[k] == "<" {
                        let start = k + 1
                        var end = start
                        while end < n && chars[end] != ">" && chars[end] != "\n" {
                            if chars[end] == "\\" {
                                end = min(end + 2, n)
                                continue
                            }
                            end += 1
                        }
                        if end < n && chars[end] == ">" {
                            results.append(String(chars[start..<end]))
                            i = end + 1
                            continue
                        }
                    } else {
                        let start = k
                        var parenDepth = 0
                        var end = start
                        while end < n {
                            let c = chars[end]
                            if c == "\\" {
                                end = min(end + 2, n)
                                continue
                            }
                            if c == "(" {
                                parenDepth += 1
                            } else if c == ")" {
                                if parenDepth == 0 { break }
                                parenDepth -= 1
                            } else if c == " " || c == "\t" || c == "\n" {
                                break
                            }
                            end += 1
                        }
                        let clampedEnd = min(end, n)
                        if clampedEnd > start {
                            results.append(String(chars[start..<clampedEnd]))
                        }
                        i = max(i + 2, clampedEnd)
                        continue
                    }
                }
            }
            i += 1
        }
        return results
    }

    private static func extractReferenceDefinitions(from text: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"^[ \t]{0,3}\[[^\]]+\]:[ \t]*(?:<([^>\n]+)>|([^\s\n]+))"#,
            options: [.anchorsMatchLines]
        ) else {
            return []
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var results: [String] = []
        for m in matches {
            if m.range(at: 1).location != NSNotFound {
                results.append(ns.substring(with: m.range(at: 1)))
            } else if m.range(at: 2).location != NSNotFound {
                results.append(ns.substring(with: m.range(at: 2)))
            }
        }
        return results
    }

    private static func extractHTMLMediaAttributes(from text: String) -> [String] {
        guard let attrRegex = try? NSRegularExpression(
            pattern: #"\b(src|poster|srcset)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))"#,
            options: [.caseInsensitive]
        ) else {
            return []
        }
        let ns = text as NSString
        let matches = attrRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var results: [String] = []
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

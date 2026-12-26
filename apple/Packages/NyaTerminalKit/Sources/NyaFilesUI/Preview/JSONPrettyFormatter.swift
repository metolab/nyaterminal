import Foundation

/// Fast, streaming O(N) JSON pretty-printer designed for previewing minified / single-line JSON files.
/// Unlike `JSONSerialization`, this operates directly on UTF-8 bytes in a single pass, so:
/// - It works even on truncated prefixes (e.g., the first 512 KB of a multi-hundred-MB single-line JSON).
/// - It preserves object key ordering, exact numeric literals, and Unicode escape sequences.
/// - It aborts cleanly (`nil`) on JSONC-style comments (`//`, `/*`) so files like `tsconfig.json` stay untouched.
public enum JSONPrettyFormatter {
    public struct Result: Sendable, Equatable {
        public let formattedText: String
        public let lineCount: Int
        /// True when the source looks minified/compressed and should default to Formatted view.
        public let isMinified: Bool
    }

    /// Maximum raw input size eligible for automatic/toggleable preview formatting (8 MiB).
    public static let maxFormattableBytes: Int = 8 * 1024 * 1024

    /// Hard ceiling on formatted output bytes (24 MiB) to prevent memory amplification attacks
    /// (e.g. deeply nested commas expanding >30x at max indentation depth).
    public static let maxFormattedBytes: Int = 24 * 1024 * 1024

    /// Single-line length threshold above which a JSON file is considered minified.
    public static let minifiedLineThresholdBytes: Int = 240

    private static let maxIndentDepth: Int = 32
    private static let indentSpaces: [UInt8] = Array(repeating: 0x20, count: maxIndentDepth * 2)

    /// Attempts to pretty-print `raw` if `fileExtension` is `.json` and formatting meaningfully expands
    /// its structure. Returns `nil` for non-JSON files, already-formatted JSON, JSONC with comments,
    /// or files where formatting would not add structural line breaks (e.g. a single giant base64 string).
    public static func formatIfBeneficial(
        _ raw: String,
        fileExtension: String
    ) -> Result? {
        guard fileExtension.lowercased() == "json" else { return nil }
        let rawByteCount = raw.utf8.count
        guard rawByteCount >= 2, rawByteCount <= maxFormattableBytes else { return nil }

        if let result = raw.utf8.withContiguousStorageIfAvailable({ buf in
            formatUTF8Buffer(buf)
        }) {
            return result
        }
        let fallback = Array(raw.utf8)
        return fallback.withUnsafeBufferPointer { buf in
            formatUTF8Buffer(buf)
        }
    }

    private static func formatUTF8Buffer(_ bytes: UnsafeBufferPointer<UInt8>) -> Result? {
        let n = bytes.count
        let rawByteCount = n

        // Skip optional UTF-8 BOM + leading ASCII whitespace.
        var start = 0
        if n >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
            start = 3
        }
        while start < n && isASCIIWhitespace(bytes[start]) {
            start += 1
        }
        guard start < n else { return nil }
        let first = bytes[start]
        guard first == 0x7B /* { */ || first == 0x5B /* [ */ else { return nil }

        // Quick scan of original line metrics (count + max line length in bytes).
        var originalLineCount = 1
        var maxOriginalLineBytes = 0
        var curLineBytes = 0
        for idx in start..<n {
            if bytes[idx] == 0x0A {
                if curLineBytes > maxOriginalLineBytes { maxOriginalLineBytes = curLineBytes }
                curLineBytes = 0
                originalLineCount += 1
            } else if bytes[idx] != 0x0D {
                curLineBytes += 1
            }
        }
        if curLineBytes > maxOriginalLineBytes { maxOriginalLineBytes = curLineBytes }

        // Fast skip: if already well-formatted (no long lines and multiple lines), avoid wasted work.
        if originalLineCount > 4 && maxOriginalLineBytes < minifiedLineThresholdBytes {
            return nil
        }

        // Single-pass streaming formatter.
        var out: [UInt8] = []
        out.reserveCapacity(min(n + n / 2, maxFormattedBytes))

        var indent = 0
        var inString = false
        var escaped = false
        var formattedLineCount = 1
        var justClosedTopLevel = false
        var i = start

        @inline(__always)
        func appendNewlineAndIndent() -> Bool {
            let spaces = min(indent, maxIndentDepth) * 2
            guard out.count + 1 + spaces <= maxFormattedBytes else { return false }
            out.append(0x0A)
            formattedLineCount += 1
            if spaces > 0 {
                out.append(contentsOf: indentSpaces[0..<spaces])
            }
            return true
        }

        while i < n {
            if out.count >= maxFormattedBytes {
                return nil
            }
            let b = bytes[i]
            if inString {
                out.append(b)
                if b == 0x0A {
                    formattedLineCount += 1
                }
                if escaped {
                    escaped = false
                } else if b == 0x5C { // '\'
                    escaped = true
                } else if b == 0x22 { // '"'
                    inString = false
                }
                i += 1
                continue
            }

            switch b {
            case 0x20, 0x09, 0x0A, 0x0D:
                // Strip unquoted formatting whitespace; we emit canonical indentation below.
                break

            case 0x22: // '"'
                if justClosedTopLevel {
                    guard appendNewlineAndIndent() else { return nil }
                    justClosedTopLevel = false
                }
                inString = true
                out.append(b)

            case 0x7B, 0x5B: // '{', '['
                if justClosedTopLevel {
                    // Preserve NDJSON / concatenated JSON top-level object separation!
                    guard appendNewlineAndIndent() else { return nil }
                    justClosedTopLevel = false
                }
                out.append(b)
                // Keep empty `{}` and `[]` compact on one line.
                var k = i + 1
                while k < n && isASCIIWhitespace(bytes[k]) { k += 1 }
                let closing: UInt8 = (b == 0x7B) ? 0x7D : 0x5D
                if k < n && bytes[k] == closing {
                    out.append(closing)
                    i = k
                    if indent == 0 {
                        justClosedTopLevel = true
                    }
                } else {
                    indent += 1
                    guard appendNewlineAndIndent() else { return nil }
                }

            case 0x7D, 0x5D: // '}', ']'
                indent = max(0, indent - 1)
                guard appendNewlineAndIndent() else { return nil }
                out.append(b)
                if indent == 0 {
                    justClosedTopLevel = true
                }

            case 0x2C: // ','
                justClosedTopLevel = false
                out.append(b)
                guard appendNewlineAndIndent() else { return nil }

            case 0x3A: // ':'
                justClosedTopLevel = false
                guard out.count + 2 <= maxFormattedBytes else { return nil }
                out.append(0x3A)
                out.append(0x20)

            default:
                // Abort cleanly on non-JSON bytes outside strings (e.g. `//`, `/*`, `#` comments,
                // JSON5 single-quoted strings `'...'`, or arbitrary non-JSON text) so we never strip
                // whitespace inside non-RFC-8259 files like `tsconfig.json`.
                guard isJSONPrimitiveByte(b) else { return nil }
                if justClosedTopLevel {
                    guard appendNewlineAndIndent() else { return nil }
                    justClosedTopLevel = false
                }
                out.append(b)
            }

            i += 1
        }

        // Only expose Formatted view when formatting genuinely added structural line breaks.
        guard formattedLineCount >= originalLineCount + 2 else {
            return nil
        }

        let avgOriginalBytesPerLine = rawByteCount / max(1, originalLineCount)
        let isMinified = (maxOriginalLineBytes >= minifiedLineThresholdBytes
            && formattedLineCount >= max(originalLineCount * 2, originalLineCount + 4))
            || (originalLineCount <= 2 && avgOriginalBytesPerLine >= minifiedLineThresholdBytes)

        let formatted = String(decoding: out, as: UTF8.self)
        return Result(
            formattedText: formatted,
            lineCount: formattedLineCount,
            isMinified: isMinified
        )
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D
    }

    /// Valid RFC 8259 unquoted value bytes: numbers (`0-9`, `-`, `+`, `.`, `e`, `E`) and
    /// literals (`true`, `false`, `null`). Rejects comments (`/`, `#`) and single quotes (`'`).
    @inline(__always)
    private static func isJSONPrimitiveByte(_ b: UInt8) -> Bool {
        if b >= 0x30 && b <= 0x39 { return true } // 0-9
        switch b {
        case 0x2D, 0x2B, 0x2E, 0x45, // - + . E
             0x61, 0x65, 0x66, 0x6C, 0x6E, 0x72, 0x73, 0x74, 0x75: // a e f l n r s t u
            return true
        default:
            return false
        }
    }
}

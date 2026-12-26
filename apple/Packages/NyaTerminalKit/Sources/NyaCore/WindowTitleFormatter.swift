import Foundation

/// Normalized directory path key used to group windows sharing the same directory on a machine.
public func normalizedDirectoryKey(for window: CoreWindowInfo) -> String? {
    if let raw = window.cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
        return normalizeDirectoryPath(raw)
    }
    if let extracted = extractPathFromShellTitle(stripTitleDecorations(window.title)) {
        return normalizeDirectoryPath(extracted)
    }
    return nil
}

/// Short directory display name for Line 1 (or parent directory hierarchy header).
public func directoryDisplayName(for window: CoreWindowInfo) -> String {
    if let raw = window.cwd, let folder = folderDisplayName(from: raw) {
        return folder
    }
    let cleaned = stripTitleDecorations(window.title)
    if let extracted = extractFolderFromShellTitle(cleaned) {
        return extracted
    }
    return displayTitle(for: window)
}

public func displayTitle(for window: CoreWindowInfo) -> String {
    if let custom = window.labels[LabelKey.name]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !custom.isEmpty {
        return custom
    }
    let cleaned = stripTitleDecorations(window.title)
    if !cleaned.isEmpty && !isShellDefaultTitle(cleaned) {
        return cleaned
    }
    if let cwd = window.cwd, let folder = folderDisplayName(from: cwd) {
        return folder
    }
    if let extracted = extractFolderFromShellTitle(cleaned) {
        return extracted
    }
    return cleaned.isEmpty ? "Terminal" : cleaned
}

/// Strips animated CLI/Agent spinner prefixes (Braille dots, stars, bullets) so titles stay calm.
internal func stripTitleDecorations(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    let spinnerChars: Set<Character> = ["✳", "✶", "✢", "✽", "✻", "◐", "◑", "◒", "◓", "·", "•"]
    var scalars = trimmed[...]
    while let first = scalars.first {
        let isBraille = first.unicodeScalars.allSatisfy { (0x2800...0x28FF).contains($0.value) }
        if isBraille || spinnerChars.contains(first) || first.isWhitespace {
            scalars = scalars.dropFirst()
        } else {
            break
        }
    }
    return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Detects shell-default prompt titles like `user@host:~/Code/app`, `~/Code/app`, `/path/to/dir`,
/// or bare shell names (`zsh`, `bash`, `fish`) so we can show a clean folder basename instead.
private func isShellDefaultTitle(_ title: String) -> Bool {
    let lower = title.lowercased()
    let shells: Set<String> = ["zsh", "-zsh", "bash", "-bash", "fish", "-fish", "sh", "-sh", "dash", "tcsh", "csh"]
    if shells.contains(lower) { return true }
    if title == "~" || title.hasPrefix("~/") || title.hasPrefix("/") { return true }
    if let atIdx = title.firstIndex(of: "@"),
       let colonIdx = title[atIdx...].firstIndex(of: ":") {
        let hostPart = title[title.index(after: atIdx)..<colonIdx]
        let pathPart = title[title.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
        if !hostPart.isEmpty && !hostPart.contains(" ")
            && (pathPart == "~" || pathPart.hasPrefix("~/") || pathPart.hasPrefix("/")) {
            return true
        }
    }
    return false
}

internal func normalizeDirectoryPath(_ raw: String) -> String {
    if raw == "/" || raw == "~" { return raw }
    var s = raw
    while s.count > 1 && s.hasSuffix("/") {
        s.removeLast()
    }
    return s
}

internal func extractPathFromShellTitle(_ title: String) -> String? {
    if let atIdx = title.firstIndex(of: "@"),
       let colonIdx = title[atIdx...].firstIndex(of: ":") {
        let pathPart = title[title.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
        if pathPart == "~" || pathPart.hasPrefix("~/") || pathPart.hasPrefix("/") {
            return pathPart
        }
    }
    if title == "~" || title.hasPrefix("~/") || title.hasPrefix("/") {
        return title
    }
    return nil
}

internal func extractFolderFromShellTitle(_ title: String) -> String? {
    if let atIdx = title.firstIndex(of: "@"),
       let colonIdx = title[atIdx...].firstIndex(of: ":") {
        let pathPart = title[title.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
        return folderDisplayName(from: pathPart)
    }
    if title == "~" || title.hasPrefix("~/") || title.hasPrefix("/") {
        return folderDisplayName(from: title)
    }
    return nil
}

internal func folderDisplayName(from rawPath: String) -> String? {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if trimmed == "~" || trimmed == "/root" { return "~" }
    #if os(macOS)
    let home = NSHomeDirectory()
    if trimmed == home { return "~" }
    #endif
    for prefix in ["/Users/", "/home/"] where trimmed.hasPrefix(prefix) {
        let rest = trimmed.dropFirst(prefix.count).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !rest.isEmpty && !rest.contains("/") {
            return "~"
        }
    }
    let stripped = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    if stripped.isEmpty { return "/" }
    return stripped.split(separator: "/").last.map(String.init)
}

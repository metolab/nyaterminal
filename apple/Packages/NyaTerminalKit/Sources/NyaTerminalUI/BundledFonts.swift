import CoreText
import Foundation
import os

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Registers bundled open-source programming & CJK fonts (`Resources/Fonts`) for this process
/// via CoreText so both `libghostty` and SwiftUI previews resolve them identically to installed fonts,
/// and validates custom / system font family names with memoized CoreText lookups so Ghostty never
/// falls back to a proportional CJK font for ASCII text and Settings stays instant.
public enum BundledFonts {
    private static let log = Logger(subsystem: "moe.lyn.nyaterminal.v2", category: "fonts")

    @MainActor private static var didRegister = false
    @MainActor private static var familyExistsCache: [String: Bool] = [:]
    @MainActor private static var cachedSystemMonoFamilies: [String]?

    /// Bundled font files packaged by SwiftPM into `Bundle.module`.
    public static var files: [URL] {
        ["ttf", "otf"].flatMap { ext in
            Bundle.module.urls(forResourcesWithExtension: ext, subdirectory: nil) ?? []
        }
    }

    /// Registers all bundled `.ttf` and `.otf` fonts once per process before `TerminalController` starts.
    @MainActor
    public static func register() {
        guard !didRegister else { return }
        didRegister = true
        let urls = files
        if urls.isEmpty {
            log.error("No bundled fonts found in NyaTerminalUI resource bundle")
            return
        }
        for url in urls {
            var error: Unmanaged<CFError>?
            if !CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) {
                let reason = error?.takeRetainedValue().localizedDescription ?? "unknown"
                log.error("Could not register font \(url.lastPathComponent, privacy: .public): \(reason, privacy: .public)")
            }
        }
    }

    /// Returns `true` if CoreText can actually resolve `family` (the exact same lookup Ghostty uses).
    /// Memoized per family name so typing in Settings never stalls the main thread.
    @MainActor
    public static func fontFamilyExists(_ family: String) -> Bool {
        register()
        let trimmed = family.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if let cached = familyExistsCache[trimmed] {
            return cached
        }
        let exists = Self.coreTextFamilyExists(trimmed)
        familyExistsCache[trimmed] = exists
        return exists
    }

    private nonisolated static func coreTextFamilyExists(_ trimmed: String) -> Bool {
        let attrs = [kCTFontFamilyNameAttribute: trimmed] as CFDictionary
        let desc = CTFontDescriptorCreateWithAttributes(attrs)
        let matches = CTFontDescriptorCreateMatchingFontDescriptors(desc, nil) as? [CTFontDescriptor]
        return !(matches ?? []).isEmpty
    }

    /// Safely resolves the primary monospace font family for Ghostty.
    @MainActor
    public static func resolvedPrimaryFamily(_ requested: String) -> String {
        register()
        let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, fontFamilyExists(trimmed) {
            return trimmed
        }
        if fontFamilyExists("JetBrains Mono") {
            return "JetBrains Mono"
        }
        return "Menlo"
    }

    /// Safely resolves the CJK fallback font family for Ghostty (returns `nil` if empty or unavailable).
    @MainActor
    public static func resolvedCJKFamily(_ requested: String) -> String? {
        register()
        let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if fontFamilyExists(trimmed) {
            return trimmed
        }
        return fontFamilyExists("PingFang SC") ? "PingFang SC" : nil
    }

    /// Asynchronously scans installed system monospace font families off the main thread and caches
    /// the result so opening Settings never stutters.
    @MainActor
    public static func loadSystemMonospaceFamilies(excluding excluded: Set<String> = []) async -> [String] {
        register()
        if let cached = cachedSystemMonoFamilies {
            return cached.filter { !excluded.contains($0) }
        }
        let scanned: [String] = await Task.detached(priority: .userInitiated) {
            let names = (CTFontManagerCopyAvailableFontFamilyNames() as? [String]) ?? []
            var out: [String] = []
            for family in names {
                if family.hasPrefix(".") { continue }
                let attrs = [kCTFontFamilyNameAttribute: family] as CFDictionary
                let desc = CTFontDescriptorCreateWithAttributes(attrs)
                let font = CTFontCreateWithFontDescriptor(desc, 13, nil)
                let traits = CTFontGetSymbolicTraits(font)
                if traits.contains(.traitMonoSpace), Self.coreTextFamilyExists(family) {
                    out.append(family)
                }
            }
            return out.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        }.value
        cachedSystemMonoFamilies = scanned
        for fam in scanned {
            familyExistsCache[fam] = true
        }
        return scanned.filter { !excluded.contains($0) }
    }
}

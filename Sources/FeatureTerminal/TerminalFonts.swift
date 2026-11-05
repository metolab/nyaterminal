import CoreText
import Foundation
import os

/// The font terminals draw Latin text, code and symbols in: monospaced fonts made for code, under open licences, that ship with
/// the app in `Resources/Fonts`, with their licences in Settings › About. The system's fonts are not offered.
///
/// Terminals split a font this way, as iTerm2's Font and Non-ASCII Font do: a code font's CJK, if it has any, is not one a person
/// would choose, and a CJK font's Latin is not one made for code. Ghostty reads them as a list, the first for every character it
/// has and the next for the rest. See `TerminalCJKFont`.
public enum TerminalFont: String, CaseIterable, Codable, Sendable {
    case jetBrainsMono
    case firaCode
    case cascadiaCode
    case sourceCodePro
    case ibmPlexMono
    case hack

    public static let `default` = TerminalFont.jetBrainsMono

    /// The family as the font files name it, which is how Ghostty and SwiftUI find it, and how it is shown.
    public var family: String {
        switch self {
        case .jetBrainsMono: "JetBrains Mono"
        case .firaCode: "Fira Code"
        case .cascadiaCode: "Cascadia Code"
        case .sourceCodePro: "Source Code Pro"
        case .ibmPlexMono: "IBM Plex Mono"
        case .hack: "Hack"
        }
    }
}

/// The font for Chinese, Japanese and Korean, which a code font does not have: what Ghostty falls back to after `TerminalFont`.
public enum TerminalCJKFont: String, CaseIterable, Codable, Sendable {
    /// The system's: PingFang, on every Mac and iPhone, so it costs the app nothing. Japanese kana are in it too.
    case pingFang
    /// Source Han Sans' monospaced cut, bundled.
    case notoSansMonoCJK

    public static let `default` = TerminalCJKFont.pingFang

    public var family: String {
        switch self {
        case .pingFang: "PingFang SC"
        case .notoSansMonoCJK: "Noto Sans Mono CJK SC"
        }
    }
}

/// The bundled font files, registered for this process only: Ghostty finds a font by its family through CoreText, which sees
/// a registered file as it sees an installed one. Nothing is installed on the system.
enum BundledFonts {
    private static let log = Logger(subsystem: "moe.lyn.nyaterminal", category: "fonts")

    /// Once, before the first surface reads its configuration. Later calls do nothing.
    @MainActor static func register() {
        _ = registered
    }

    /// The files in `Resources/Fonts`, which the build puts at the top of this module's bundle.
    static var files: [URL] {
        ["ttf", "otf"].flatMap { Bundle.module.urls(forResourcesWithExtension: $0, subdirectory: nil) ?? [] }
    }

    @MainActor private static let registered: Void = {
        let urls = files
        for url in urls {
            var error: Unmanaged<CFError>?
            if !CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) {
                let reason = error?.takeRetainedValue().localizedDescription ?? "unknown"
                log.error("could not register \(url.lastPathComponent, privacy: .public): \(reason, privacy: .public)")
            }
        }
        if urls.isEmpty { log.error("no bundled fonts") }
    }()
}

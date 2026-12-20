import SwiftUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

private struct BrandRGB {
    let red: Double
    let green: Double
    let blue: Double

    init(_ red: Double, _ green: Double, _ blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    init(hex: Int) {
        self.init(
            Double((hex >> 16) & 0xFF) / 255,
            Double((hex >> 8) & 0xFF) / 255,
            Double(hex & 0xFF) / 255
        )
    }

    /// Dark appearance palette lifted 18% toward white.
    var lifted: BrandRGB {
        BrandRGB(red + (1 - red) * 0.18, green + (1 - green) * 0.18, blue + (1 - blue) * 0.18)
    }
}

private extension Color {
    static func brandAdaptive(light: BrandRGB, dark: BrandRGB) -> Color {
        #if canImport(AppKit)
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
        })
        #else
        Color(uiColor: UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
        })
        #endif
    }
}

/// Vector logo palette matching legacy NyaTerminal.
enum BrandPalette {
    static let pink = Color.brandAdaptive(light: BrandRGB(hex: 0xF29BB2), dark: BrandRGB(hex: 0xF29BB2).lifted)
    static let mint = Color.brandAdaptive(light: BrandRGB(hex: 0x7ECFB3), dark: BrandRGB(hex: 0x7ECFB3).lifted)
    static let peach = Color.brandAdaptive(light: BrandRGB(hex: 0xF6AE8A), dark: BrandRGB(hex: 0xF6AE8A).lifted)
    static let lavender = Color.brandAdaptive(light: BrandRGB(hex: 0xAE9BE6), dark: BrandRGB(hex: 0xAE9BE6).lifted)
    static let tile = Color.brandAdaptive(light: BrandRGB(hex: 0xFFFFFF), dark: BrandRGB(hex: 0x241E2B))
    static let text = Color.brandAdaptive(light: BrandRGB(hex: 0x3B2F42), dark: BrandRGB(hex: 0xF2EBF4))
}

public enum Brand {
    public static let name = "Nya Terminal"
}

/// Full logo lockup matching legacy NyaTerminal: optional mark, cat-eared "nya" wordmark, and "terminal".
public struct BrandLockup: View {
    private let height: CGFloat
    private let showsMark: Bool
    private let showsProduct: Bool

    public init(height: CGFloat = 50, showsMark: Bool = true, showsProduct: Bool = true) {
        self.height = height
        self.showsMark = showsMark
        self.showsProduct = showsProduct
    }

    public var body: some View {
        HStack(alignment: .center, spacing: height * 10 / 50) {
            if showsMark {
                BrandMark().frame(width: height * 64 / 50, height: height * 64 / 50)
            }
            BrandWordmark().frame(width: height * 196 / 128, height: height)
            if showsProduct {
                Text(verbatim: "terminal")
                    .font(.system(size: height * 30 / 50, weight: .regular, design: .rounded))
                    .foregroundStyle(BrandPalette.text)
                    .padding(.top, -height * 4 / 50)
                    .fixedSize()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: Brand.name))
        .accessibilityAddTraits(.isImage)
    }
}

/// Cat-eared `~` over `❯` and cursor mark in a 200-unit vector canvas.
public struct BrandMark: View {
    public init() {}

    public var body: some View {
        Canvas { context, canvas in
            let side = min(canvas.width, canvas.height)
            context.translateBy(x: (canvas.width - side) / 2, y: (canvas.height - side) / 2)
            let unit = side / 200
            context.scaleBy(x: unit, y: unit)
            context.translateBy(x: 4, y: 3)
            var cat = context
            cat.translateBy(x: 96, y: 74.8)
            cat.scaleBy(x: 1.2, y: 1.2)
            cat.stroke(Self.cat, with: .color(BrandPalette.pink), style: BrandWordmark.line(5.833))
            cat.stroke(Self.eyes, with: .color(BrandPalette.pink), style: BrandWordmark.line(6.417))
            context.stroke(Self.prompt, with: .color(BrandPalette.mint), style: BrandWordmark.line(7))
            context.stroke(Self.cursor, with: .color(BrandPalette.lavender), style: BrandWordmark.line(7))
        }
        .accessibilityHidden(true)
    }

    private static let cat = BrandSVGPath.parse(
        "M-50 12C-50 -8 -38 -16 -26 -16C-12 -16 -6 -8 0 0C8 10 14 16 26 16C40 16 48 4 50 -6"
            + "M-42.5 -9.5L-46 -34L-34.8 -14.4ZM-16.9 -14.6L-6 -34L-10 -11Z"
    )
    private static let eyes = BrandSVGPath.parse("M-33 3h.01M-19 3h.01")
    private static let prompt = BrandSVGPath.parse("M36 116L62 138L36 160")
    private static let cursor = BrandSVGPath.parse("M80 160H124")
}

/// App icon tile containing `BrandMark`.
public struct BrandIcon: View {
    private let size: CGFloat

    public init(size: CGFloat = 64) {
        self.size = size
    }

    public var body: some View {
        let tile = RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
        BrandMark()
            .frame(width: size, height: size)
            .background(BrandPalette.tile, in: tile)
            .overlay(tile.strokeBorder(.primary.opacity(0.08), lineWidth: 1))
            .shadow(color: .black.opacity(0.12), radius: size * 0.04, y: size * 0.02)
            .accessibilityHidden(true)
    }
}

/// The cat-eared "nya" vector wordmark in its 196×128 design box.
public struct BrandWordmark: View {
    public init() {}

    public var body: some View {
        Canvas { context, size in
            let unit = min(size.width / 196, size.height / 128)
            context.translateBy(x: (size.width - 196 * unit) / 2, y: (size.height - 128 * unit) / 2)
            context.scaleBy(x: unit, y: unit)
            context.translateBy(x: -36, y: -26)
            let line = Self.line(7)
            context.stroke(Self.letterN, with: .color(BrandPalette.pink), style: line)
            context.stroke(Self.eyes, with: .color(BrandPalette.pink), style: Self.line(7.7))
            context.stroke(Self.letterY, with: .color(BrandPalette.mint), style: line)
            let bowl = Path(ellipseIn: CGRect(x: 178 - 21, y: 79 - 21, width: 42, height: 42))
            context.stroke(bowl, with: .color(BrandPalette.peach), style: line)
            context.stroke(BrandSVGPath.parse("M199 58V100"), with: .color(BrandPalette.peach), style: line)
        }
    }

    private static let eyes = BrandSVGPath.parse("M63 74h.01M77 74h.01")

    static func line(_ width: CGFloat) -> StrokeStyle {
        StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
    }

    private static let letterN = BrandSVGPath.parse(
        "M48 100V80C48 68 54 60 58 58L60 45L68 54Q70 52.5 72 54L80 45L82 58C86 60 92 68 92 80V100"
    )
    private static let letterY = BrandSVGPath.parse(
        "M106 58L129 100M146 58L121 120C116 134 130 140 150 138L200 134C214 133 222 126 220 114"
    )
}

private enum BrandSVGPath {
    static func parse(_ data: String) -> Path {
        var path = Path()
        var tokens = Tokens(data)
        var command: Character = "M"
        var current = CGPoint.zero
        while let next = tokens.next() {
            if case .command(let letter) = next {
                command = letter
                if letter == "Z" || letter == "z" { path.closeSubpath() }
                continue
            }
            tokens.pushBack()
            guard segment(command, &path, &current, &tokens) else { return path }
            if command == "M" { command = "L" }
        }
        return path
    }

    private static func segment(
        _ command: Character, _ path: inout Path, _ current: inout CGPoint, _ tokens: inout Tokens
    ) -> Bool {
        switch command {
        case "M":
            current = tokens.point()
            path.move(to: current)
        case "L":
            current = tokens.point()
            path.addLine(to: current)
        case "H", "h":
            current.x = (command == "h" ? current.x : 0) + tokens.number()
            path.addLine(to: current)
        case "V":
            current.y = tokens.number()
            path.addLine(to: current)
        case "C":
            let first = tokens.point(), second = tokens.point()
            current = tokens.point()
            path.addCurve(to: current, control1: first, control2: second)
        case "Q":
            let control = tokens.point()
            current = tokens.point()
            path.addQuadCurve(to: current, control: control)
        default:
            return false
        }
        return true
    }

    private enum Token {
        case command(Character)
        case number(CGFloat)
    }

    private struct Tokens {
        private var items: [Token] = []
        private var index = 0

        init(_ data: String) {
            var number = ""
            func flush() {
                if let value = Double(number) { items.append(.number(CGFloat(value))) }
                number = ""
            }
            for character in data {
                if character.isLetter {
                    flush()
                    items.append(.command(character))
                } else if character == "-" {
                    flush()
                    number = "-"
                } else if character == " " || character == "," {
                    flush()
                } else if character == ".", number.contains(".") {
                    flush()
                    number = "."
                } else {
                    number.append(character)
                }
            }
            flush()
        }

        mutating func next() -> Token? {
            guard index < items.count else { return nil }
            defer { index += 1 }
            return items[index]
        }

        mutating func pushBack() {
            index -= 1
        }

        mutating func number() -> CGFloat {
            guard case .number(let value)? = next() else { return 0 }
            return value
        }

        mutating func point() -> CGPoint {
            let across = number()
            return CGPoint(x: across, y: number())
        }
    }
}

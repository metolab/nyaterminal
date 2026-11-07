import SwiftUI

/// The app's logo, drawn from the same path data as `Design/AppIcon/nya-wordmark.svg`, so that it stays sharp at any size
/// and takes the design's dark colours, each lifted 18% toward white. See `Design/README.md`.
enum BrandPalette {
    static let pink = Color.adaptive(light: RGB(hex: 0xF29BB2), dark: RGB(hex: 0xF29BB2).lifted)
    static let mint = Color.adaptive(light: RGB(hex: 0x7ECFB3), dark: RGB(hex: 0x7ECFB3).lifted)
    static let peach = Color.adaptive(light: RGB(hex: 0xF6AE8A), dark: RGB(hex: 0xF6AE8A).lifted)
    static let lavender = Color.adaptive(light: RGB(hex: 0xAE9BE6), dark: RGB(hex: 0xAE9BE6).lifted)
    /// The icon's ground: white, and the design's dark background in the dark.
    static let tile = Color.adaptive(light: RGB(hex: 0xFFFFFF), dark: RGB(hex: 0x241E2B))
    /// The lockup's "terminal", as the design's text colour.
    static let text = Color.adaptive(light: RGB(hex: 0x3B2F42), dark: RGB(hex: 0xF2EBF4))
}

/// The full logo, as the design's lockup has it: the mark, the "nya" wordmark, and "terminal" beside them, in colour.
public struct BrandLockup: View {
    private let height: CGFloat
    private let showsMark: Bool
    private let showsProduct: Bool

    /// - Parameters:
    ///   - height: the wordmark's box. The mark and "terminal" are sized from it, as in the design: 64 and 30 to its 50.
    ///   - showsMark: the mark before the wordmark. Without it, for where the app's icon is already in view or the words alone say enough.
    ///   - showsProduct: "terminal" after the wordmark. Without it, for where there is no room: "nya" still says whose.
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

/// What the app is called wherever a person reads it. The bundle's name says the same, see `project.yml`.
public enum Brand {
    public static let name = "Nya Terminal"
}

/// The mark on its own, with no tile: a cat-eared `~` over a `❯` and a cursor. The geometry is `Design/AppIcon/make_icon.py`'s, in its
/// 200-unit box, as `Design/AppIcon/nyaterminal-mark.svg` has it.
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

    private static let cat = SVGPath.parse(
        "M-50 12C-50 -8 -38 -16 -26 -16C-12 -16 -6 -8 0 0C8 10 14 16 26 16C40 16 48 4 50 -6"
            + "M-42.5 -9.5L-46 -34L-34.8 -14.4ZM-16.9 -14.6L-6 -34L-10 -11Z"
    )
    private static let eyes = SVGPath.parse("M-33 3h.01M-19 3h.01")
    private static let prompt = SVGPath.parse("M36 116L62 138L36 160")
    private static let cursor = SVGPath.parse("M80 160H124")
}

/// The app's icon as the app draws it, for an About page: `BrandMark` on the icon's tile, sharp at any size and following the
/// appearance.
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

/// The "nya" wordmark that every Nya app shares: the n has cat ears, the y ends in a tail. Its box is the design's 196 by 128.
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
            context.stroke(SVGPath.parse("M199 58V100"), with: .color(BrandPalette.peach), style: line)
        }
    }

    private static let eyes = SVGPath.parse("M63 74h.01M77 74h.01")

    static func line(_ width: CGFloat) -> StrokeStyle {
        StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
    }
    private static let letterN = SVGPath.parse(
        "M48 100V80C48 68 54 60 58 58L60 45L68 54Q70 52.5 72 54L80 45L82 58C86 60 92 68 92 80V100"
    )
    private static let letterY = SVGPath.parse(
        "M106 58L129 100M146 58L121 120C116 134 130 140 150 138L200 134C214 133 222 126 220 114"
    )
}

/// Reads the little of SVG's path data the brand's paths use: M, L, H, V, C, Q and Z, and h. Absolute but for `h`.
enum SVGPath {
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
            // Numbers after a move are lines, as SVG reads them.
            if command == "M" { command = "L" }
        }
        return path
    }

    /// One segment of `command` from the numbers next in `tokens`. False for a command it does not know.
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

extension RGB {
    init(hex: Int) {
        self.init(
            Double((hex >> 16) & 0xFF) / 255, Double((hex >> 8) & 0xFF) / 255, Double(hex & 0xFF) / 255
        )
    }

    /// The design's dark appearance: lifted 18% toward white.
    var lifted: RGB {
        RGB(red + (1 - red) * 0.18, green + (1 - green) * 0.18, blue + (1 - blue) * 0.18)
    }
}

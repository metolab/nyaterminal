import Foundation

// How many columns a cell's symbol covers, exactly as herdr counts them. The encoder skips the cells a wide symbol covers
// and repaints after one that shrank, so a different count than herdr's would overwrite half an ideograph or leave a cell
// unwritten. herdr's `cell_width` (`src/protocol/render_ansi.rs`) is unicode-width 0.2.2's `str::width`, ported here
// with its tables in EndpointVTEncoderWidthTables.swift.

enum EndpointCellWidth {
    /// herdr's `cell_width`.
    static func of(_ symbol: String) -> Int {
        let utf8 = symbol.utf8
        // One byte is one ASCII scalar, and unicode-width counts every scalar up to U+00A0 as one column in a string.
        if utf8.count == 1 { return 1 }
        if utf8.isEmpty { return 0 }
        if isHalfwidthKatakanaVoiced(symbol) { return 2 }
        return stringWidth(symbol)
    }

    /// herdr's `is_halfwidth_katakana_voiced_grapheme`: unicode-width counts the voiced mark as a column of its own,
    /// terminals draw the pair as two.
    private static func isHalfwidthKatakanaVoiced(_ symbol: String) -> Bool {
        let scalars = symbol.unicodeScalars
        guard scalars.count == 2, let base = scalars.first?.value, let mark = scalars.last?.value else { return false }
        return (0xFF66...0xFF9D).contains(base) && (mark == 0xFF9E || mark == 0xFF9F)
    }

    /// unicode-width's `str_width`: a fold from the end, each scalar seeing what follows it.
    static func stringWidth(_ symbol: String) -> Int {
        var sum = 0
        var next = WidthInfo.default
        for scalar in symbol.unicodeScalars.reversed() {
            let (add, info) = widthInString(scalar.value, next)
            sum += add
            next = info
        }
        return max(sum, 0)
    }

    /// unicode-width's `width_in_str`.
    private static func widthInString(_ scalar: UInt32, _ following: WidthInfo) -> (Int, WidthInfo) {
        var next = following
        if next.isEmojiPresentation {
            if startsEmojiPresentationSequence(scalar) {
                return (next.isZWJEmojiPresentation ? 0 : 2, .emojiPresentation)
            }
            next = next.unsetEmojiPresentation()
        }
        if scalar <= 0xA0 {
            // Controls count as a column in a string, but a CR before LF is part of the newline.
            return scalar == 0x0A ? (1, .lineFeed) : (scalar == 0x0D && next == .lineFeed ? 0 : 1, .default)
        }
        if next != .default {
            if let result = presentationSelector(scalar, &next) { return result }
            if let result = scriptLigature(scalar, next) { return result }
            if let result = emojiSequence(scalar, next) { return result }
            if let result = kiratRai(scalar, next) { return result }
        }
        let (width, info) = lookupWidth(scalar)
        return (width, info)
    }

    /// The variation selectors and ligature-transparent marks at the start of `width_in_str`'s fast path.
    private static func presentationSelector(_ scalar: UInt32, _ next: inout WidthInfo) -> (Int, WidthInfo)? {
        if let selected = selecting(scalar, next) { return (0, selected) }
        if next.isTextPresentation {
            if startsNonIdeographicTextPresentationSequence(scalar) { return (1, .default) }
            next = next.unsetTextPresentation()
        } else if next.isVS123 {
            if [0x2018, 0x2019, 0x201C, 0x201D].contains(scalar) { return (2, .default) }
            next = next.unsetVS123()
        }
        if next.isLigatureTransparent {
            if scalar == 0x200D { return (0, next.settingZWJBit()) }
            if isLigatureTransparent(scalar) { return (0, next) }
        }
        return nil
    }

    private static func selecting(_ scalar: UInt32, _ next: WidthInfo) -> WidthInfo? {
        switch scalar {
        case 0xFE0F: next.setEmojiPresentation()
        case 0xFE01: next.setVS123()
        case 0xFE0E: next.setTextPresentation()
        default: nil
        }
    }

    /// The ligature arms of `width_in_str`'s match: Arabic, Hebrew, Khmer, Buginese.
    private static func scriptLigature(_ scalar: UInt32, _ next: WidthInfo) -> (Int, WidthInfo)? {
        switch next {
        case .joiningGroupAlef:
            if scalar == 0x644 || (0x6B5...0x6B8).contains(scalar) || [0x76A, 0x8A6, 0x8C7].contains(scalar) {
                return (0, .default)
            }
            if isTransparentZeroWidth(scalar) { return (0, .joiningGroupAlef) }
        case .zwjHebrewLetterLamed where scalar == 0x05D0: return (0, .default)
        case .khmerCoengEligibleLetter where scalar == 0x17D2: return (-1, .default)
        case .zwjBugineseLetterYa where scalar == 0x1A17: return (0, .bugineseVowelSignIZWJLetterYa)
        case .bugineseVowelSignIZWJLetterYa where scalar == 0x1A15: return (0, .default)
        default: return moreScriptLigature(scalar, next)
        }
        return nil
    }

    /// The ligature arms of `width_in_str`'s match: Tifinagh, Lisu, Old Turkic.
    private static func moreScriptLigature(_ scalar: UInt32, _ next: WidthInfo) -> (Int, WidthInfo)? {
        let tifinaghConsonant = (0x2D31...0x2D65).contains(scalar) || scalar == 0x2D6F
        switch next {
        case .tifinaghConsonant where scalar == 0x2D7F: return (1, .tifinaghJoinerConsonant)
        case .zwjTifinaghConsonant:
            if scalar == 0x2D7F { return (1, .tifinaghJoinerConsonant) }
            if tifinaghConsonant { return (0, .default) }
        case .tifinaghJoinerConsonant where tifinaghConsonant: return (-1, .default)
        case .lisuToneLetterMyaNaJeu where (0xA4F8...0xA4FB).contains(scalar): return (0, .default)
        case .zwjOldTurkicLetterOrkhonI where scalar == 0x10C32: return (0, .default)
        default: break
        }
        return nil
    }

    /// The emoji arms of `width_in_str`'s match: modifiers, flags, ZWJ sequences, keycaps and tag sequences.
    private static func emojiSequence(_ scalar: UInt32, _ next: WidthInfo) -> (Int, WidthInfo)? {
        let regional = (0x1F1E6...0x1F1FF).contains(scalar)
        switch next {
        case .emojiModifier where isEmojiModifierBase(scalar): return (0, .emojiPresentation)
        case .regionalIndicator where regional, .severalRegionalIndicator where regional:
            return (1, .severalRegionalIndicator)
        case .emojiPresentation where scalar == 0x200D, .severalRegionalIndicator where scalar == 0x200D,
             .evenRegionalIndicatorZWJPresentation where scalar == 0x200D,
             .oddRegionalIndicatorZWJPresentation where scalar == 0x200D, .emojiModifier where scalar == 0x200D:
            return (0, .zwjEmojiPresentation)
        case .zwjEmojiPresentation: return zwjEmoji(scalar)
        case .vs16ZWJEmojiPresentation where startsEmojiPresentationSequence(scalar): return (0, .emojiPresentation)
        case .vs16KeycapZWJEmojiPresentation where (0x30...0x39).contains(scalar) || scalar == 0x23 || scalar == 0x2A:
            return (0, .emojiPresentation)
        case .regionalIndicatorZWJPresentation where regional, .oddRegionalIndicatorZWJPresentation where regional:
            return (-1, .evenRegionalIndicatorZWJPresentation)
        case .evenRegionalIndicatorZWJPresentation where regional: return (3, .oddRegionalIndicatorZWJPresentation)
        default: return tagSequence(scalar, next)
        }
    }

    /// The arms for what follows a zero width joiner in an emoji sequence.
    private static func zwjEmoji(_ scalar: UInt32) -> (Int, WidthInfo)? {
        switch scalar {
        case 0x20E3: return (0, .keycapZWJEmojiPresentation)
        case 0x1F1E6...0x1F1FF: return (1, .regionalIndicatorZWJPresentation)
        case 0x1F3FB...0x1F3FF: return (0, .emojiModifier)
        case 0xE007F: return (0, .tagEndZWJEmojiPresentation)
        default: return lookupWidth(scalar).1 == .emojiPresentation ? (0, .emojiPresentation) : nil
        }
    }

    /// The arms for tag sequences (subdivision flags), read backwards from the cancel tag.
    private static func tagSequence(_ scalar: UInt32, _ next: WidthInfo) -> (Int, WidthInfo)? {
        let letter = (0xE0061...0xE007A).contains(scalar)
        let digit = (0xE0030...0xE0039).contains(scalar)
        let letters: [WidthInfo] = [
            .tagEndZWJEmojiPresentation, .tagA1EndZWJEmojiPresentation, .tagA2EndZWJEmojiPresentation,
            .tagA3EndZWJEmojiPresentation, .tagA4EndZWJEmojiPresentation, .tagA5EndZWJEmojiPresentation,
            .tagA6EndZWJEmojiPresentation
        ]
        if letter, let index = letters.firstIndex(of: next), index < 6 { return (0, letters[index + 1]) }
        if digit, letters.prefix(5).contains(next) { return (0, .tagD1EndZWJEmojiPresentation) }
        if digit, next == .tagD1EndZWJEmojiPresentation { return (0, .tagD2EndZWJEmojiPresentation) }
        if digit, next == .tagD2EndZWJEmojiPresentation { return (0, .tagD3EndZWJEmojiPresentation) }
        if scalar == 0x1F3F4, letters.suffix(4).contains(next) || next == .tagD3EndZWJEmojiPresentation {
            return (0, .emojiPresentation)
        }
        return nil
    }

    /// The Kirat Rai vowel sign arms, last in `width_in_str`'s match.
    private static func kiratRai(_ scalar: UInt32, _ next: WidthInfo) -> (Int, WidthInfo)? {
        switch (next, scalar) {
        case (.kiratRaiVowelSignE, 0x16D63), (.kiratRaiVowelSignE, 0x16D69), (.kiratRaiVowelSignAI, 0x16D63):
            return (0, .default)
        case (.kiratRaiVowelSignE, 0x16D67): return (0, .kiratRaiVowelSignAI)
        case (.kiratRaiVowelSignE, 0x16D68): return (1, .kiratRaiVowelSignE)
        default: return nil
        }
    }

    /// unicode-width's `lookup_width`: the trie gives 0, 1 or 2 columns, or 3 for a scalar with a role in sequences.
    static func lookupWidth(_ scalar: UInt32) -> (Int, WidthInfo) {
        let tables = EndpointVTEncoderWidthTables.self
        let point = Int(scalar)
        let middle = Int(tables.root[point >> 13])
        let leaf = Int(tables.middle[middle * 64 + (point >> 7 & 0x3F)])
        let packed = tables.leaves[leaf * 32 + (point >> 2 & 0x1F)]
        let width = Int(packed >> (2 * UInt8(point & 0b11)) & 0b11)
        return width < 3 ? (width, .default) : special(scalar)
    }

    /// The scalars `lookup_width` gives 3 for, with the width and state its match gives them; the rest are emoji.
    private static let specials: [Special] = [
        Special(0x0A...0x0A, 1, .lineFeed), Special(0x5DC...0x5DC, 1, .hebrewLetterLamed),
        Special(0x622...0x882, 1, .joiningGroupAlef), Special(0x1780...0x17AF, 1, .khmerCoengEligibleLetter),
        Special(0x17D8...0x17D8, 3, .default), Special(0x1A10...0x1A10, 1, .bugineseLetterYa),
        Special(0x2D31...0x2D6F, 1, .tifinaghConsonant), Special(0xA4FC...0xA4FD, 1, .lisuToneLetterMyaNaJeu),
        Special(0xFE01...0xFE01, 0, .vs123), Special(0xFE0E...0xFE0E, 0, .vs15), Special(0xFE0F...0xFE0F, 0, .vs16),
        Special(0x10C03...0x10C03, 1, .oldTurkicLetterOrkhonI), Special(0x16D67...0x16D67, 1, .kiratRaiVowelSignE),
        Special(0x16D68...0x16D68, 1, .kiratRaiVowelSignAI), Special(0x1F1E6...0x1F1FF, 1, .regionalIndicator),
        Special(0x1F3FB...0x1F3FF, 2, .emojiModifier)
    ]

    private struct Special {
        var scalars: ClosedRange<UInt32>
        var width: Int
        var info: WidthInfo

        init(_ scalars: ClosedRange<UInt32>, _ width: Int, _ info: WidthInfo) {
            (self.scalars, self.width, self.info) = (scalars, width, info)
        }
    }

    private static func special(_ scalar: UInt32) -> (Int, WidthInfo) {
        guard let entry = specials.first(where: { $0.scalars.contains(scalar) }) else { return (2, .emojiPresentation) }
        return (entry.width, entry.info)
    }

    /// unicode-width's `starts_emoji_presentation_seq`: whether VS16 after this scalar makes it two columns.
    static func startsEmojiPresentationSequence(_ scalar: UInt32) -> Bool {
        let leaf: Int
        switch scalar >> 10 {
        case 0x0: leaf = 0
        case 0x8: leaf = 1
        case 0x9: leaf = 2
        case 0xA: leaf = 3
        case 0xC: leaf = 4
        case 0x7C: leaf = 5
        case 0x7D: leaf = 6
        default: return false
        }
        let byte = EndpointVTEncoderWidthTables.emojiPresentation[leaf * 128 + Int((scalar >> 3) & 0x7F)]
        return (byte >> UInt8(scalar & 7)) & 1 == 1
    }

    private static func startsNonIdeographicTextPresentationSequence(_ scalar: UInt32) -> Bool {
        contains(EndpointVTEncoderWidthTables.textPresentation, scalar)
    }

    private static func isEmojiModifierBase(_ scalar: UInt32) -> Bool {
        contains(EndpointVTEncoderWidthTables.emojiModifierBase, scalar)
    }

    /// unicode-width's `is_transparent_zero_width`, for the Lam-Alef ligature.
    private static func isTransparentZeroWidth(_ scalar: UInt32) -> Bool {
        lookupWidth(scalar).0 == 0 && !contains(EndpointVTEncoderWidthTables.nonTransparentZeroWidths, scalar)
    }

    private static func isLigatureTransparent(_ scalar: UInt32) -> Bool {
        switch scalar {
        case 0x34F, 0x17B4...0x17B5, 0x180B...0x180D, 0x180F, 0x200D, 0xFE00...0xFE0F, 0xE0100...0xE01EF: true
        default: false
        }
    }

    private static func contains(_ ranges: [ClosedRange<UInt32>], _ scalar: UInt32) -> Bool {
        var low = 0
        var high = ranges.count
        while low < high {
            let mid = (low + high) / 2
            if scalar < ranges[mid].lowerBound {
                high = mid
            } else if scalar > ranges[mid].upperBound {
                low = mid + 1
            } else {
                return true
            }
        }
        return false
    }
}

extension EndpointCellWidth {
    /// unicode-width's `WidthInfo`: what a scalar tells the one before it, read backwards through a string. The setters
    /// keep the crate's operator precedence, so they only ever add their bit to a ligature state.
    struct WidthInfo: Equatable {
        var raw: UInt16

        static let `default` = WidthInfo(raw: 0)
        static let lineFeed = WidthInfo(raw: 0b0000_0000_0000_0001)
        static let emojiModifier = WidthInfo(raw: 0b0000_0000_0000_0010)
        static let regionalIndicator = WidthInfo(raw: 0b0000_0000_0000_0011)
        static let severalRegionalIndicator = WidthInfo(raw: 0b0000_0000_0000_0100)
        static let emojiPresentation = WidthInfo(raw: 0b0000_0000_0000_0101)
        static let zwjEmojiPresentation = WidthInfo(raw: 0b0001_0000_0000_0110)
        static let vs16ZWJEmojiPresentation = WidthInfo(raw: 0b1001_0000_0000_0110)
        static let keycapZWJEmojiPresentation = WidthInfo(raw: 0b0001_0000_0000_0111)
        static let vs16KeycapZWJEmojiPresentation = WidthInfo(raw: 0b1001_0000_0000_0111)
        static let regionalIndicatorZWJPresentation = WidthInfo(raw: 0b0000_0000_0000_1001)
        static let evenRegionalIndicatorZWJPresentation = WidthInfo(raw: 0b0000_0000_0000_1010)
        static let oddRegionalIndicatorZWJPresentation = WidthInfo(raw: 0b0000_0000_0000_1011)
        static let tagEndZWJEmojiPresentation = WidthInfo(raw: 0b0000_0000_0001_0000)
        static let tagD1EndZWJEmojiPresentation = WidthInfo(raw: 0b0000_0000_0001_0001)
        static let tagD2EndZWJEmojiPresentation = WidthInfo(raw: 0b0000_0000_0001_0010)
        static let tagD3EndZWJEmojiPresentation = WidthInfo(raw: 0b0000_0000_0001_0011)
        static let tagA1EndZWJEmojiPresentation = WidthInfo(raw: 0b0000_0000_0001_1001)
        static let tagA2EndZWJEmojiPresentation = WidthInfo(raw: 0b0000_0000_0001_1010)
        static let tagA3EndZWJEmojiPresentation = WidthInfo(raw: 0b0000_0000_0001_1011)
        static let tagA4EndZWJEmojiPresentation = WidthInfo(raw: 0b0000_0000_0001_1100)
        static let tagA5EndZWJEmojiPresentation = WidthInfo(raw: 0b0000_0000_0001_1101)
        static let tagA6EndZWJEmojiPresentation = WidthInfo(raw: 0b0000_0000_0001_1110)
        static let kiratRaiVowelSignE = WidthInfo(raw: 0b0000_0000_0010_0000)
        static let kiratRaiVowelSignAI = WidthInfo(raw: 0b0000_0000_0010_0001)
        static let vs123 = WidthInfo(raw: 0b0000_0010_0000_0000)
        static let vs15 = WidthInfo(raw: 0b0100_0000_0000_0000)
        static let vs16 = WidthInfo(raw: 0b1000_0000_0000_0000)
        static let joiningGroupAlef = WidthInfo(raw: 0b0011_0000_1111_1111)
        static let hebrewLetterLamed = WidthInfo(raw: 0b0011_1000_0000_0000)
        static let zwjHebrewLetterLamed = WidthInfo(raw: 0b0011_1100_0000_0000)
        static let bugineseLetterYa = WidthInfo(raw: 0b0011_1000_0000_0001)
        static let zwjBugineseLetterYa = WidthInfo(raw: 0b0011_1100_0000_0001)
        static let bugineseVowelSignIZWJLetterYa = WidthInfo(raw: 0b0011_1100_0000_0010)
        static let tifinaghConsonant = WidthInfo(raw: 0b0011_1000_0000_0011)
        static let zwjTifinaghConsonant = WidthInfo(raw: 0b0011_1100_0000_0011)
        static let tifinaghJoinerConsonant = WidthInfo(raw: 0b0011_1100_0000_0100)
        static let lisuToneLetterMyaNaJeu = WidthInfo(raw: 0b0011_1100_0000_0101)
        static let oldTurkicLetterOrkhonI = WidthInfo(raw: 0b0011_1000_0000_0110)
        static let zwjOldTurkicLetterOrkhonI = WidthInfo(raw: 0b0011_1100_0000_0110)
        static let khmerCoengEligibleLetter = WidthInfo(raw: 0b0011_1100_0000_0111)

        private static let ligatureTransparentMask: UInt16 = 0b0010_0000_0000_0000

        private var isLigatureState: Bool { raw & Self.ligatureTransparentMask == Self.ligatureTransparentMask }
        var isLigatureTransparent: Bool { raw & 0b0000_1000_0000_0000 != 0 }
        var isEmojiPresentation: Bool { raw & Self.vs16.raw != 0 }
        var isZWJEmojiPresentation: Bool { raw & 0b1011_0000_0000_0000 == 0b1001_0000_0000_0000 }
        var isTextPresentation: Bool { raw & Self.vs15.raw != 0 }
        var isVS123: Bool { raw & Self.vs123.raw != 0 }

        func settingZWJBit() -> WidthInfo { WidthInfo(raw: raw | 0b0000_0100_0000_0000) }

        func setEmojiPresentation() -> WidthInfo {
            isLigatureState || raw & 0b1001_0000_0000_0000 == 0b0001_0000_0000_0000
                ? WidthInfo(raw: raw | Self.vs16.raw) : .vs16
        }

        func unsetEmojiPresentation() -> WidthInfo {
            isLigatureState ? WidthInfo(raw: raw & ~Self.vs16.raw) : .default
        }

        func setTextPresentation() -> WidthInfo { isLigatureState ? WidthInfo(raw: raw | Self.vs15.raw) : .vs15 }
        func unsetTextPresentation() -> WidthInfo { WidthInfo(raw: raw & ~Self.vs15.raw) }
        func setVS123() -> WidthInfo { isLigatureState ? WidthInfo(raw: raw | Self.vs123.raw) : .vs123 }
        func unsetVS123() -> WidthInfo { WidthInfo(raw: raw & ~Self.vs123.raw) }
    }
}

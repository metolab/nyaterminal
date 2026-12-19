import Foundation

/// Classifies terminal writeback bytes emitted by `libghostty`'s `InMemoryTerminalSession.write`
/// callback into genuine user input vs. automatic terminal-emulator query responses / passive
/// reports (focus in/out, DA1/DA2/DA3, DSR/CPR, DECRQM, Kitty keyboard query replies, XTWINOPS /
/// Mode-2048 resize reports, OSC color/clipboard/7501 replies, DCS XTVERSION/XTGETTCAP/DECRQSS,
/// Kitty graphics APC replies, or no-button mouse-hover motion).
///
/// Mirror of `nyaterminald::osc::is_genuine_user_input` so passive observer devices never steal
/// Last-Input-Wins ownership or pollute PTY stdin with duplicate escape replies — even when
/// connected to older remote daemons.
public enum TerminalInputClassifier {
    public static func isGenuineUserInput(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            let bytes = raw.bindMemory(to: UInt8.self)
            var pos = 0
            while pos < bytes.count {
                guard let next = consumeAutomaticReply(bytes, start: pos), next > pos else {
                    return true
                }
                pos = next
            }
            return false
        }
    }

    private static func consumeAutomaticReply(
        _ bytes: UnsafeBufferPointer<UInt8>,
        start: Int
    ) -> Int? {
        guard start + 1 < bytes.count, bytes[start] == 0x1B else { return nil }
        switch bytes[start + 1] {
        case 0x5B: // '[' CSI
            return consumeAutoCSI(bytes, bodyStart: start + 2)
        case 0x5D: // ']' OSC
            return consumeAutoOSC(bytes, bodyStart: start + 2)
        case 0x50: // 'P' DCS
            return consumeAutoDCS(bytes, bodyStart: start + 2)
        case 0x5F: // '_' APC
            return consumeAutoAPC(bytes, bodyStart: start + 2)
        default:
            return nil
        }
    }

    private static func consumeAutoCSI(
        _ bytes: UnsafeBufferPointer<UInt8>,
        bodyStart: Int
    ) -> Int? {
        var i = bodyStart
        while i < bytes.count, !(0x40...0x7E).contains(bytes[i]) {
            if bytes[i] < 0x20 || bytes[i] >= 0x7F { return nil }
            i += 1
        }
        guard i < bytes.count else { return nil }
        let finalByte = bytes[i]
        let bodyCount = i - bodyStart
        let next = i + 1

        func isDigitOrSemi(_ idx: Int) -> Bool {
            let b = bytes[idx]
            return (b >= 0x30 && b <= 0x39) || b == 0x3B
        }

        func allDigitsOrSemi(from lo: Int, to hi: Int) -> Bool {
            guard lo <= hi else { return false }
            var k = lo
            while k < hi {
                if !isDigitOrSemi(k) { return false }
                k += 1
            }
            return true
        }

        func hasPrefix(_ prefix: [UInt8]) -> Bool {
            guard bodyCount >= prefix.count else { return false }
            for idx in 0..<prefix.count where bytes[bodyStart + idx] != prefix[idx] {
                return false
            }
            return true
        }

        let isAuto: Bool
        switch finalByte {
        case 0x49, 0x4F: // 'I' (Focus In) / 'O' (Focus Out)
            isAuto = (bodyCount == 0)

        case 0x63: // 'c' DA1 (?...c), DA2 (>...c), DA3 (=...c)
            if bodyCount >= 1,
               bytes[bodyStart] == 0x3F || bytes[bodyStart] == 0x3E || bytes[bodyStart] == 0x3D {
                isAuto = allDigitsOrSemi(from: bodyStart + 1, to: i)
            } else {
                isAuto = false
            }

        case 0x6E: // 'n' DSR / Color-scheme DSR (CSI ... n / CSI ? ... n)
            let pStart = (bodyCount > 0 && bytes[bodyStart] == 0x3F) ? bodyStart + 1 : bodyStart
            isAuto = (i > pStart) && allDigitsOrSemi(from: pStart, to: i)

        case 0x52: // 'R' CPR / Extended CPR (CSI row;col R / CSI ? row;col R)
            let pStart = (bodyCount > 0 && bytes[bodyStart] == 0x3F) ? bodyStart + 1 : bodyStart
            var hasSemi = false
            var ok = i > pStart
            var k = pStart
            while k < i {
                if bytes[k] == 0x3B { hasSemi = true }
                else if bytes[k] < 0x30 || bytes[k] > 0x39 { ok = false; break }
                k += 1
            }
            isAuto = ok && hasSemi

        case 0x79: // 'y' DECRQM (CSI ... $ y / CSI ? ... $ y)
            if bodyCount >= 2, bytes[i - 1] == 0x24 /* '$' */ {
                let pStart = bytes[bodyStart] == 0x3F ? bodyStart + 1 : bodyStart
                isAuto = (i - 1 > pStart) && allDigitsOrSemi(from: pStart, to: i - 1)
            } else {
                isAuto = false
            }

        case 0x75: // 'u' Kitty keyboard protocol query reply (CSI ? flags u — user keys never have '?')
            if bodyCount >= 2, bytes[bodyStart] == 0x3F {
                isAuto = allDigitsOrSemi(from: bodyStart + 1, to: i)
            } else {
                isAuto = false
            }

        case 0x74: // 't' XTWINOPS / Mode 2048 in-band resize notification (CSI 4;/6;/8;/48;...t)
            let matchedPrefix = hasPrefix([0x34, 0x3B])
                || hasPrefix([0x36, 0x3B])
                || hasPrefix([0x38, 0x3B])
                || hasPrefix([0x34, 0x38, 0x3B])
            if matchedPrefix {
                var ok = true
                var k = bodyStart
                while k < i {
                    let b = bytes[k]
                    if !((b >= 0x30 && b <= 0x39) || b == 0x3B || b == 0x3A) {
                        ok = false
                        break
                    }
                    k += 1
                }
                isAuto = ok
            } else {
                isAuto = false
            }

        case 0x4D, 0x6D: // 'M' / 'm' SGR mouse passive hover motion without any button pressed
            if bodyCount >= 2, bytes[bodyStart] == 0x3C /* '<' */ {
                var cb: UInt32 = 0
                var digits = 0
                var k = bodyStart + 1
                while k < i, bytes[k] != 0x3B {
                    let b = bytes[k]
                    guard b >= 0x30 && b <= 0x39 else {
                        digits = 0
                        break
                    }
                    cb = cb &* 10 &+ UInt32(b - 0x30)
                    digits += 1
                    k += 1
                }
                isAuto = (digits > 0) && ((cb & 0x23) == 0x23)
            } else {
                isAuto = false
            }

        default:
            isAuto = false
        }

        return isAuto ? next : nil
    }

    private static func findOSCEnd(
        _ bytes: UnsafeBufferPointer<UInt8>,
        start: Int
    ) -> (bodyEnd: Int, next: Int)? {
        var i = start
        while i < bytes.count {
            if bytes[i] == 0x07 {
                return (i, i + 1)
            }
            if bytes[i] == 0x1B, i + 1 < bytes.count, bytes[i + 1] == 0x5C {
                return (i, i + 2)
            }
            i += 1
        }
        return nil
    }

    private static func findSTEnd(
        _ bytes: UnsafeBufferPointer<UInt8>,
        start: Int
    ) -> (bodyEnd: Int, next: Int)? {
        var i = start
        while i + 1 < bytes.count {
            if bytes[i] == 0x1B, bytes[i + 1] == 0x5C {
                return (i, i + 2)
            }
            i += 1
        }
        return nil
    }

    private static func sliceStartsWith(
        _ bytes: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        prefix: [UInt8]
    ) -> Bool {
        guard end - start >= prefix.count else { return false }
        for idx in 0..<prefix.count where bytes[start + idx] != prefix[idx] {
            return false
        }
        return true
    }

    private static func consumeAutoOSC(
        _ bytes: UnsafeBufferPointer<UInt8>,
        bodyStart: Int
    ) -> Int? {
        guard let (end, next) = findOSCEnd(bytes, start: bodyStart) else { return nil }
        let autoPrefixes: [[UInt8]] = [
            Array("4;".utf8),
            Array("10;".utf8),
            Array("11;".utf8),
            Array("12;".utf8),
            Array("17;".utf8),
            Array("19;".utf8),
            Array("52;".utf8),
            Array("104;".utf8),
            Array("7501;".utf8),
        ]
        for p in autoPrefixes where sliceStartsWith(bytes, start: bodyStart, end: end, prefix: p) {
            return next
        }
        return nil
    }

    private static func consumeAutoDCS(
        _ bytes: UnsafeBufferPointer<UInt8>,
        bodyStart: Int
    ) -> Int? {
        guard let (end, next) = findSTEnd(bytes, start: bodyStart) else { return nil }
        let autoPrefixes: [[UInt8]] = [
            Array(">|".utf8),
            Array("1+r".utf8),
            Array("0+r".utf8),
            Array("1$r".utf8),
            Array("0$r".utf8),
            Array("!|".utf8),
        ]
        for p in autoPrefixes where sliceStartsWith(bytes, start: bodyStart, end: end, prefix: p) {
            return next
        }
        return nil
    }

    private static func consumeAutoAPC(
        _ bytes: UnsafeBufferPointer<UInt8>,
        bodyStart: Int
    ) -> Int? {
        guard let (end, next) = findSTEnd(bytes, start: bodyStart) else { return nil }
        return sliceStartsWith(bytes, start: bodyStart, end: end, prefix: [0x47 /* 'G' */]) ? next : nil
    }
}

"""Reads unicode-width 0.2.2's src/tables.rs and prints the Swift tables file (non-cjk)."""
import base64, re, sys, textwrap

src = open(sys.argv[1]).read()

def block(name):
    m = re.search(r'static ' + name + r'\b[^=]*= (?:Align\d+\()?\[(.*?)\n\]\)?;', src, re.S)
    assert m, name
    return m.group(1)

def nested(name):
    """Sub-arrays of a 2-D static, without the cjk-only ones."""
    body = block(name)
    subs, cjk = [], False
    for part in re.finditer(r'(#\[cfg\(feature = "cjk"\)\]\s*)?\[(.*?)\]', body, re.S):
        if part.group(1):
            continue
        subs.append([int(x, 16) for x in re.findall(r'0x[0-9A-F]+', part.group(2))])
    return subs

root = [int(x, 16) for x in re.findall(r'0x[0-9A-F]+', block('WIDTH_ROOT'))]
middle = nested('WIDTH_MIDDLE')
leaves = nested('WIDTH_LEAVES')
emoji = nested('EMOJI_PRESENTATION_LEAVES')
assert len(root) == 256 and len(middle) == 16 and all(len(m) == 64 for m in middle)
assert len(leaves) == 163 and all(len(l) == 32 for l in leaves), (len(leaves))
assert len(emoji) == 7 and all(len(l) == 128 for l in emoji)

def b64(name, data):
    text = base64.b64encode(bytes(data)).decode()
    lines = textwrap.wrap(text, 112)
    out = [f'    static let {name}: [UInt8] = decode("""']
    out += ['        ' + l for l in lines]
    out.append('        """)')
    return out

def ranges3(name):
    body = block(name)
    pairs = re.findall(r'\(\[0x([0-9A-F]+), 0x([0-9A-F]+), 0x([0-9A-F]+)\], \[0x([0-9A-F]+), 0x([0-9A-F]+), 0x([0-9A-F]+)\]\)', body)
    res = []
    for p in pairs:
        lo = int(p[0], 16) | int(p[1], 16) << 8 | int(p[2], 16) << 16
        hi = int(p[3], 16) | int(p[4], 16) << 8 | int(p[5], 16) << 16
        res.append((lo, hi))
    return res

def leaf_ranges(fn_name, prefix):
    m = re.search(r'pub fn ' + fn_name + r'.*?match top_bits \{(.*?)_ => return false', src, re.S)
    res = []
    for top, leaf in re.findall(r'0x([0-9A-F]+) => &(' + prefix + r'_\d+)', m.group(1)):
        body = block(leaf)
        for lo, hi in re.findall(r'\(0x([0-9A-F]+), 0x([0-9A-F]+)\)', body):
            base = int(top, 16) << 8
            res.append((base | int(lo, 16), base | int(hi, 16)))
    return res

def range_list(name, rs):
    out = [f'    static let {name}: [ClosedRange<UInt32>] = [']
    items = [f'0x{lo:X}...0x{hi:X}' for lo, hi in rs]
    line = '       '
    for it in items:
        if len(line) + len(it) + 2 > 118:
            out.append(line.rstrip())
            line = '       '
        line += ' ' + it + ','
    out.append(line.rstrip().rstrip(','))
    out.append('    ]')
    return out

nontransparent = ranges3('NON_TRANSPARENT_ZERO_WIDTHS')
text_pres = leaf_ranges('starts_non_ideographic_text_presentation_seq', 'TEXT_PRESENTATION_LEAF')
modifier_base = leaf_ranges('is_emoji_modifier_base', 'EMOJI_MODIFIER_LEAF')
assert nontransparent == sorted(nontransparent) and text_pres == sorted(text_pres) and modifier_base == sorted(modifier_base)

out = ['import Foundation', '',
'// unicode-width 0.2.2\'s tables (Unicode 17), without its `cjk` feature, as herdr v0.9.5 builds it. Generated from the',
'// crate\'s `src/tables.rs`; regenerate rather than edit. The tries are base64 so they cost nothing to compile.', '',
'enum EndpointVTEncoderWidthTables {',
'    /// `WIDTH_ROOT`, `WIDTH_MIDDLE` and `WIDTH_LEAVES`: a three level trie of two bit widths, see `lookup_width`.']
out += b64('root', root)
out += b64('middle', sum(middle, []))
out += b64('leaves', sum(leaves, []))
out.append('    /// `EMOJI_PRESENTATION_LEAVES`: bitmaps of what starts an emoji presentation sequence.')
out += b64('emojiPresentation', sum(emoji, []))
out.append('    /// `NON_TRANSPARENT_ZERO_WIDTHS`: zero width but not `Joining_Type=Transparent`.')
out += range_list('nonTransparentZeroWidths', nontransparent)
out.append('    /// `TEXT_PRESENTATION_LEAF_*`: what forms a non-ideographic text presentation sequence with VS15.')
out += range_list('textPresentation', text_pres)
out.append('    /// `EMOJI_MODIFIER_LEAF_*`: `Emoji_Modifier_Base`.')
out += range_list('emojiModifierBase', modifier_base)
out += ['',
'    private static func decode(_ text: String) -> [UInt8] {',
'        [UInt8](Data(base64Encoded: text, options: .ignoreUnknownCharacters) ?? Data())',
'    }',
'}']
print('\n'.join(out))

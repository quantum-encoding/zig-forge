// Record what CoreText reads from a TrueType font, as the external anchor for zfont's parser:
//
//     swift tools/coretext_anchor.swift fonts/Inter-Regular.ttf > src/testdata/coretext-inter.txt
//
// One line per code point: code point (hex), glyph id, advance in font units, and the bounding
// box of the glyph path's points, on-curve and control (CGPath.boundingBox), in font units.
// The font is opened at a size equal to its units per em, so points are font units.
import CoreGraphics
import CoreText
import Foundation

let path = CommandLine.arguments[1]
let data = try! Data(contentsOf: URL(fileURLWithPath: path)) as CFData
let cg = CGFont(CGDataProvider(data: data)!)!
let upm = CGFloat(cg.unitsPerEm)
let font = CTFontCreateWithGraphicsFont(cg, upm, nil, nil)

var cps: [UInt32] = Array(0x20...0x7E)
cps += [0xA0, 0xC5, 0xDF, 0xE9, 0xFC, 0x1FA, 0x3A9, 0x416, 0x1EA0, 0x2014, 0x201C, 0x201D, 0x2026,
        0x20AC, 0x2190, 0x2192, 0x2500, 0x2502, 0x256D, 0x2588, 0x25B6, 0x2713, 0x6F22, 0xFB01,
        0xFFFD, 0x1F600]

print("# CoreText, \(path.split(separator: "/").last!), unitsPerEm \(Int(upm))")
for cp in cps {
    var units = Array(String(UnicodeScalar(cp)!).utf16)
    var glyphs = [CGGlyph](repeating: 0, count: units.count)
    _ = CTFontGetGlyphsForCharacters(font, &units, &glyphs, units.count)
    var g = glyphs[0]
    var adv = CGSize.zero
    CTFontGetAdvancesForGlyphs(font, .horizontal, &g, &adv, 1)
    var line = String(format: "%04X %d %.3f", cp, g, adv.width)
    if let p = CTFontCreatePathForGlyph(font, g, nil), !p.isEmpty {
        let b = p.boundingBox
        line += String(format: " %.3f %.3f %.3f %.3f", b.minX, b.minY, b.maxX, b.maxY)
    }
    print(line)
}

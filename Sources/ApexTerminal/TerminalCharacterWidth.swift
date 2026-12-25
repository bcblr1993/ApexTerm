import Foundation

/// Terminal columns for a grapheme, independent of the process's C locale.
public enum TerminalCharacterWidth {
    /// Returns the number of terminal grid columns (0, 1, or 2) occupied by `character`.
    public static func columns(_ character: Character) -> Int {
        if let ascii = character.asciiValue, ascii >= 0x20 && ascii < 0x7F {
            return 1
        }
        let scalars = character.unicodeScalars
        guard let base = scalars.first else { return 0 }

        // Pure combining / zero-width / format / control graphemes occupy 0 columns.
        if scalars.allSatisfy(isZeroWidthScalar) {
            return 0
        }

        // East Asian Wide / Fullwidth base glyphs always occupy 2 columns regardless of trailing variation selectors.
        if isEastAsianWide(base.value) {
            return 2
        }

        // Explicit Unicode Variation Selectors (U+FE0E text vs U+FE0F emoji presentation).
        var lastVariationSelector: UInt32?
        for scalar in scalars {
            if scalar.value == 0xFE0E || scalar.value == 0xFE0F {
                lastVariationSelector = scalar.value
            }
        }
        if lastVariationSelector == 0xFE0F {
            return 2
        }

        let hasZWJ = scalars.contains(where: { $0.value == 0x200D })
        let hasSkinToneModifier = scalars.contains(where: { (0x1F3FB...0x1F3FF).contains($0.value) })

        // U+FE0E forces narrow text presentation (1 column) for non-ZWJ/non-skin-tone symbols
        // such as `⌚\u{FE0E}` or `❤\u{FE0E}`.
        if lastVariationSelector == 0xFE0E && !hasZWJ && !hasSkinToneModifier {
            return 1
        }

        if hasSkinToneModifier || scalars.contains(where: { $0.properties.isEmojiPresentation }) {
            return 2
        }

        if hasZWJ && scalars.contains(where: { $0.properties.isEmoji }) {
            return 2
        }

        // Regional indicator flag pairs (e.g. 🇨🇳) occupy 2 columns.
        var regionalIndicatorCount = 0
        for scalar in scalars where (0x1F1E6...0x1F1FF).contains(scalar.value) {
            regionalIndicatorCount += 1
            if regionalIndicatorCount >= 2 {
                return 2
            }
        }

        return 1
    }

    /// Returns the total terminal column width of a plain string (grapheme by grapheme).
    public static func columns(of string: String) -> Int {
        var total = 0
        for character in string {
            total += columns(character)
        }
        return total
    }

    private static func isZeroWidthScalar(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        let category = scalar.properties.generalCategory
        if category == .nonspacingMark || category == .enclosingMark || category == .control {
            return true
        }
        // Format characters (ZWJ 0x200D, ZWNJ 0x200C, ZWSP 0x200B, Word Joiner 0x2060,
        // BOM 0xFEFF, Bidi controls, Tag characters) are zero-width; soft hyphen (0x00AD) is 1 column.
        if category == .format && value != 0x00AD {
            return true
        }
        // Hangul Jungseong and Jongseong (medial vowels / trailing consonants) combine onto leading Jamo.
        if (0x1160...0x11FF).contains(value) {
            return true
        }
        return false
    }

    private static func isEastAsianWide(_ value: UInt32) -> Bool {
        if (0x1100...0x115F).contains(value) || value == 0x2329 || value == 0x232A {
            return true
        }
        if (0x2E80...0xA4CF).contains(value) && value != 0x303F {
            return true
        }
        if (0xA960...0xA97C).contains(value) ||
           (0xAC00...0xD7A3).contains(value) ||
           (0xF900...0xFAFF).contains(value) ||
           (0xFE10...0xFE19).contains(value) ||
           (0xFE30...0xFE6F).contains(value) ||
           (0xFF00...0xFF60).contains(value) ||
           (0xFFE0...0xFFE6).contains(value) {
            return true
        }
        if (0x16FE0...0x16FE4).contains(value) ||
           (0x17000...0x187F7).contains(value) ||
           (0x18800...0x18CD5).contains(value) ||
           (0x18D00...0x18D08).contains(value) ||
           (0x1AFF0...0x1B122).contains(value) ||
           (0x1B132...0x1B167).contains(value) ||
           (0x1B170...0x1B2FB).contains(value) ||
           (0x1F200...0x1F202).contains(value) ||
           (0x1F210...0x1F23B).contains(value) ||
           (0x1F240...0x1F248).contains(value) ||
           (0x1F250...0x1F251).contains(value) ||
           (0x20000...0x3FFFD).contains(value) {
            return true
        }
        return false
    }
}

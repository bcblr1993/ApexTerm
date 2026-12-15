import Foundation

/// Consume SGR operands sequentially so RGB channel values never become style codes.
struct SGRStyle: Equatable {
    var foreground: String?
    var index: Int?
    var bold: Bool
    var dim = false
    var background: String? = nil
    var backgroundIndex: Int? = nil
    var italic = false
    var underline = false
    var strikethrough = false
    var inverse = false
    var linkURI: String? = nil

    private static let standard = ["#1E1E1E", "#FF453A", "#30D158", "#FFD60A", "#0A84FF", "#BF5AF2", "#64D2FF", "#FFFFFF", "#8E8E93", "#FF6961", "#77DD77", "#FDFD96", "#84B6F4", "#FDCAE1", "#B2FBA5", "#FFFFFF"]

    mutating func apply(param: String) {
        if param.isEmpty {
            apply([0])
            return
        }
        // Reject private/non-SGR parameter prefixes (e.g. '>', '<', '=', '?') so sequences like
        // modifyOtherKeys (`\e[>4;1m`) or Kitty keyboard (`\e[<u`) never alter SGR attributes.
        guard param.unicodeScalars.allSatisfy({ ($0.value >= 0x30 && $0.value <= 0x39) || $0.value == 0x3B || $0.value == 0x3A }) else {
            return
        }
        if !param.contains(":") {
            apply(param.split(separator: ";", omittingEmptySubsequences: false).compactMap { $0.isEmpty ? 0 : Int($0) })
            return
        }
        var codes: [Int] = []
        for segment in param.split(separator: ";", omittingEmptySubsequences: false) {
            if !segment.contains(":") {
                if let code = Int(segment) {
                    codes.append(code)
                } else if segment.isEmpty {
                    codes.append(0)
                }
                continue
            }
            let subparts = segment.split(separator: ":", omittingEmptySubsequences: false)
            guard let lead = subparts.first, let leadCode = Int(lead) else { continue }
            switch leadCode {
            case 4:
                if subparts.count >= 2, subparts[1] == "0" {
                    codes.append(24)
                } else {
                    codes.append(4)
                }
            case 38, 48:
                guard subparts.count >= 3, let mode = Int(subparts[1]) else { continue }
                if mode == 5 {
                    codes.append(contentsOf: [leadCode, 5, Int(subparts[2]) ?? 0])
                } else if mode == 2, subparts.count >= 5 {
                    // ITU T.416 allows either 38:2:R:G:B (5 parts) or 38:2:CS:R:G:B (6 parts)
                    let rIndex = subparts.count >= 6 ? 3 : 2
                    let r = Int(subparts[rIndex]) ?? 0
                    let g = Int(subparts[rIndex + 1]) ?? 0
                    let b = Int(subparts[rIndex + 2]) ?? 0
                    codes.append(contentsOf: [leadCode, 2, r, g, b])
                }
            default:
                codes.append(leadCode)
            }
        }
        apply(codes)
    }

    mutating func apply(_ input: [Int]) {
        let codes = input.isEmpty ? [0] : input
        var offset = 0
        while offset < codes.count {
            let code = codes[offset]
            switch code {
            case 0:
                // SGR 0 resets visual attributes while preserving an active OSC 8 hyperlink.
                let activeLink = linkURI
                self = SGRStyle(foreground: nil, index: nil, bold: false)
                self.linkURI = activeLink
            case 1: bold = true
            case 2: dim = true
            case 3: italic = true
            case 4: underline = true
            case 7: inverse = true
            case 9: strikethrough = true
            case 22: bold = false; dim = false
            case 23: italic = false
            case 24: underline = false
            case 27: inverse = false
            case 29: strikethrough = false
            case 49: background = nil; backgroundIndex = nil
            case 40...47, 100...107:
                let slot = code < 100 ? code - 40 : code - 100 + 8
                backgroundIndex = slot; background = Self.standard[slot]
            case 39: foreground = nil; index = nil
            case 30...37, 90...97:
                let slot = code < 90 ? code - 30 : code - 90 + 8
                index = slot; foreground = Self.standard[slot]
            case 38, 48, 58:
                if offset + 1 < codes.count, codes[offset + 1] == 2 {
                    if offset + 4 < codes.count {
                        if code != 58 {
                            let rgb = codes[(offset + 2)...(offset + 4)].map { max(0, min(255, $0)) }
                            let color = String(format: "#%02X%02X%02X", rgb[0], rgb[1], rgb[2])
                            if code == 38 { foreground = color; index = nil }
                            else { background = color; backgroundIndex = nil }
                        }
                        offset += 4
                    } else {
                        offset = codes.count
                    }
                } else if offset + 1 < codes.count, codes[offset + 1] == 5 {
                    if offset + 2 < codes.count {
                        if code != 58 {
                            let slot = codes[offset + 2]
                            let color = VTParser.colorFrom256Palette(slot)
                            let paletteIndex = (0..<16).contains(slot) ? slot : nil
                            if code == 38 { foreground = color; index = paletteIndex }
                            else { background = color; backgroundIndex = paletteIndex }
                        }
                        offset += 2
                    } else {
                        offset = codes.count
                    }
                }
            default: break
            }
            offset += 1
        }
    }
    var hasVisualAttributes: Bool {
        foreground != nil || index != nil || bold || dim || background != nil || backgroundIndex != nil || italic || underline || strikethrough || inverse
    }

    func visualEquals(_ other: SGRStyle) -> Bool {
        foreground == other.foreground &&
        index == other.index &&
        bold == other.bold &&
        dim == other.dim &&
        background == other.background &&
        backgroundIndex == other.backgroundIndex &&
        italic == other.italic &&
        underline == other.underline &&
        strikethrough == other.strikethrough &&
        inverse == other.inverse
    }

    var escapeSequence: String {
        var codes = ["0"]
        if bold { codes.append("1") }
        if dim { codes.append("2") }
        if italic { codes.append("3") }
        if underline { codes.append("4") }
        if inverse { codes.append("7") }
        if strikethrough { codes.append("9") }
        func appendColor(_ hex: String?, index: Int?, foreground: Bool) {
            if let index {
                codes.append(String(index < 8 ? (foreground ? 30 : 40) + index : (foreground ? 90 : 100) + index - 8))
            } else if let hex, let rgb = UInt32(hex.dropFirst(), radix: 16) {
                codes.append("\(foreground ? 38 : 48);2;\((rgb >> 16) & 255);\((rgb >> 8) & 255);\(rgb & 255)")
            }
        }
        appendColor(foreground, index: index, foreground: true)
        appendColor(background, index: backgroundIndex, foreground: false)
        return "\u{1B}[" + codes.joined(separator: ";") + "m"
    }

}
